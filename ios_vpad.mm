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
#include <dlfcn.h>
#include <type_traits>
#import <objc/message.h>

namespace {

static int vpadGetLiveToggle(const char* sym, int fallback) {
    using GetFn = int (*)(void);
    if (auto fn = reinterpret_cast<GetFn>(dlsym(RTLD_DEFAULT, sym))) return fn();
    return fallback;
}
static void vpadSetLiveToggle(const char* sym, int val) {
    using SetFn = void (*)(int);
    if (auto fn = reinterpret_cast<SetFn>(dlsym(RTLD_DEFAULT, sym))) fn(val);
}

constexpr int kVPadConfigVersion = 14;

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
    bool toggleMode; // Hybrid Tap/Hold when true (quick tap <240ms latches, hold >=240ms releases on lift)
    int shape;       // 0 = circle/capsule/cross, 1 = rounded rect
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
    bool cameraSwipeEnabled = false;
    CGFloat cameraSensitivity = 1.00;
    CGFloat masterOpacity = 0.72;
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
        case VPAD_CTL_L3:
        case VPAD_CTL_R3:
            return 1; // compact rounded rect
        default:
            return 0; // circle / capsule / sculpted console cross
    }
}

static int defaultHueFor(int idx) {
    switch (idx) {
        case VPAD_CTL_A:      return 3; // leaf emerald (Jump)
        case VPAD_CTL_B:      return 2; // sharingan crimson (Grab/Interact)
        case VPAD_CTL_X:      return 1; // chakra cyan (Main Attack)
        case VPAD_CTL_Y:      return 4; // kunai gold (Heavy Attack)
        case VPAD_CTL_LT:     return 1; // chakra cyan (Chakra/Jutsu)
        case VPAD_CTL_RT:     return 0; // shinobi orange (Dash/Substitution)
        case VPAD_CTL_LSTICK: return 0; // shinobi orange
        case VPAD_CTL_RSTICK: return 1; // chakra cyan
        default:              return 5; // brushed silver-slate
    }
}

// Tailored Naruto: Rise of a Ninja layout (iPhone 17 874x402pt):
// - Big L-Stick + Real Cross D-Pad
// - Ergonomic Right-Thumb Action Arc: X (Main Attack) biggest, A (Jump) big, Y/B crisp
// - Symmetric Triggers/Shoulders: LT (Chakra/Jutsu, Hybrid Tap/Hold ON) & RT (Dash/Sub) big and close,
//   LB (Block) & RB (Shuriken) cleanly above them, zero overlap with Naruto HUD, Metal HUD, or FPS pill.
static VPadItemConfig defaultItemFor(int idx) {
    VPadItemConfig c{};
    c.scale = 1.0;
    c.itemAlpha = 1.0;
    c.hidden = (idx == VPAD_CTL_L3 || idx == VPAD_CTL_R3 || idx == VPAD_CTL_DPAD); // Hide L3/R3/D-Pad by default (toggle in EDIT)
    c.locked = false;
    c.toggleMode = (idx == VPAD_CTL_LT); // LT hybrid tap/hold for effortless 2-thumb Jutsu seals
    c.shape = defaultShapeFor(idx);
    c.accentHue = defaultHueFor(idx);
    c.action = defaultActionFor(idx);

    // Pro Ergonomic Layout v10 (iPhone 17 874x402pt):
    // - Bigger thumb-friendly controls (+25-35%), D-Pad directly beside L-Stick
    // - Wide symmetric Xbox diamond Y / X B / A with generous gaps
    // - R-Stick full-sized when in STICK mode, automatically hidden when in SWIPE mode
    // - MAP & START flank top-center PAD|EDIT pill (zero overlap with Metal HUD)
    switch (idx) {
        case VPAD_CTL_LB:     c.nx = 0.076; c.ny = 0.355; c.scale = 1.00; break;
        case VPAD_CTL_LT:     c.nx = 0.180; c.ny = 0.355; c.scale = 1.00; break;
        case VPAD_CTL_LSTICK: c.nx = 0.104; c.ny = 0.735; c.scale = 1.00; break;
        case VPAD_CTL_DPAD:   c.nx = 0.275; c.ny = 0.725; c.scale = 1.00; break;

        case VPAD_CTL_RT:     c.nx = 0.815; c.ny = 0.320; c.scale = 1.00; break;
        case VPAD_CTL_RB:     c.nx = 0.918; c.ny = 0.320; c.scale = 1.00; break;
        case VPAD_CTL_Y:      c.nx = 0.868; c.ny = 0.505; c.scale = 1.00; break;
        case VPAD_CTL_X:      c.nx = 0.798; c.ny = 0.650; c.scale = 1.00; break;
        case VPAD_CTL_B:      c.nx = 0.938; c.ny = 0.650; c.scale = 1.00; break;
        case VPAD_CTL_A:      c.nx = 0.868; c.ny = 0.795; c.scale = 1.00; break;
        case VPAD_CTL_RSTICK: c.nx = 0.688; c.ny = 0.755; c.scale = 1.00; break;

        case VPAD_CTL_L3:     c.nx = 0.360; c.ny = 0.895; c.scale = 1.00; break;
        case VPAD_CTL_R3:     c.nx = 0.640; c.ny = 0.895; c.scale = 1.00; break;
        case VPAD_CTL_BACK:   c.nx = 0.375; c.ny = 0.055; c.scale = 1.00; break;
        case VPAD_CTL_START:  c.nx = 0.625; c.ny = 0.055; c.scale = 1.00; break;
        default:              c.nx = 0.500; c.ny = 0.500; break;
    }
    return c;
}

static void resetProfileLocked() {
    VPadProfile& p = vpadState().profile;
    p.name = "Shinobi Pro";
    p.enabled = true;
    p.editMode = false;
    p.snapToGrid = true;
    p.gridStep = 0.02;
    p.dynamicLeftStick = false;
    p.dynamicRightStick = false;
    p.autoCenterStick = true;
    p.hapticsEnabled = true;
    p.cameraSwipeEnabled = false;
    p.cameraSensitivity = 1.00;
    p.masterOpacity = 0.72;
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
        case 1: return [UIColor colorWithRed:0.20 green:0.84 blue:1.00 alpha:alpha]; // chakra cyan
        case 2: return [UIColor colorWithRed:0.98 green:0.30 blue:0.36 alpha:alpha]; // sharingan crimson
        case 3: return [UIColor colorWithRed:0.24 green:0.92 blue:0.54 alpha:alpha]; // leaf emerald
        case 4: return [UIColor colorWithRed:1.00 green:0.84 blue:0.26 alpha:alpha]; // kunai gold
        default:return [UIColor colorWithRed:0.80 green:0.84 blue:0.92 alpha:alpha]; // silver-slate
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
    if ([dict[@"cameraSensitivity"] respondsToSelector:@selector(doubleValue)])
        p.cameraSensitivity = std::clamp((CGFloat)[dict[@"cameraSensitivity"] doubleValue], (CGFloat)0.30, (CGFloat)3.00);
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
            ic.scale = std::clamp((CGFloat)[e[@"scale"] doubleValue], (CGFloat)0.55, (CGFloat)2.2);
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
        @"cameraSensitivity": @(p.cameraSensitivity),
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
    if (ver < 13) {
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
    if (ver < kVPadConfigVersion) {
        // v13 -> v14: keep user's button layout, recalibrate cameraSensitivity for new 1:1 swipe curve
        vpadState().profile.cameraSensitivity = 1.00;
        saveAllLocked();
    }
}

static bool isHapticsEnabledFast() {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().hapticsEnabled;
}

static UITouch* pickFreshTouch(NSSet<UITouch*>* touches) {
    for (UITouch* t in touches) {
        if (t.phase == UITouchPhaseBegan) return t;
    }
    return [touches anyObject];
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
    static std::atomic<uint32_t> g_lastRumblePair{0};
    const uint32_t pair = (uint32_t(lowFreq) << 16) | uint32_t(highFreq);
    if (pair == g_lastRumblePair.exchange(pair, std::memory_order_relaxed)) {
        return true;
    }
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
    desc.nhats = 0;  // Single clean SDL3 D-Pad button channel (b11..b14), eliminates duplicate hat/button bugs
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
        }
    }
}

static Sint16 g_lastAxisVal[6] = {0, 0, 0, 0, -32768, -32768};
static bool g_lastBtnVal[15] = {false};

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
    (void)hatMask; // D-Pad driven solely via buttons 11..14 (desc.nhats = 0)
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

static void narutoVpadConfigureAudioSessionOnce(void) {
    static std::atomic<bool> configured{false};
    if (configured.exchange(true, std::memory_order_acq_rel)) return;
    Class avCls = NSClassFromString(@"AVAudioSession");
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    if (!avCls || ![avCls respondsToSelector:sharedSel]) return;
    id session = ((id (*)(id, SEL))objc_msgSend)(avCls, sharedSel);
    if (!session) return;
    const char* catEnv = std::getenv("SDL_AUDIO_CATEGORY");
    NSString* catName = (catEnv && std::strcmp(catEnv, "playback") == 0)
        ? @"AVAudioSessionCategoryPlayback"
        : @"AVAudioSessionCategorySoloAmbient";
    NSError* err = nil;
    SEL setCatSel = NSSelectorFromString(@"setCategory:error:");
    if ([session respondsToSelector:setCatSel]) {
        ((BOOL (*)(id, SEL, NSString*, NSError**))objc_msgSend)(session, setCatSel, catName, &err);
    }
    err = nil;
    SEL setRateSel = NSSelectorFromString(@"setPreferredSampleRate:error:");
    if ([session respondsToSelector:setRateSel]) {
        ((BOOL (*)(id, SEL, double, NSError**))objc_msgSend)(session, setRateSel, 48000.0, &err);
    }
    err = nil;
    SEL setDurSel = NSSelectorFromString(@"setPreferredIOBufferDuration:error:");
    if ([session respondsToSelector:setDurSel]) {
        // Exact 1024 / 48000 = 21.333ms phase-lock with SDL_AUDIO_DEVICE_SAMPLE_FRAMES=1024
        ((BOOL (*)(id, SEL, double, NSError**))objc_msgSend)(session, setDurSel, 1024.0 / 48000.0, &err);
    }
    fprintf(stderr, "[ios_audio] Pre-configured AVAudioSession 48000Hz / 1024f (21.3ms)\n");
}

extern "C" __attribute__((visibility("default"), used))
void naruto_ios_prepare_audio_session(void) {
    narutoVpadConfigureAudioSessionOnce();
}

extern "C" __attribute__((visibility("default"), used))
void naruto_ios_register_sdl_audio_dev(uint32_t devId) {
    if (devId == 0) return;
    narutoVpadConfigureAudioSessionOnce();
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
// Pro Multi-Touch UIKit Views (v12.8: exclusiveTouch=NO, zero shadowRadius)
// ============================================================================
@protocol NarutoVPadEditDelegate <NSObject>
- (void)vpadControlSelected:(int)ctlId;
- (void)vpadControl:(int)ctlId movedToPointInContainer:(CGPoint)pt;
@end

@interface NarutoVPadPassThroughView : UIView
@end

@implementation NarutoVPadPassThroughView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
    }
    return self;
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

// Weak proxy so CADisplayLink never creates a retain cycle on NarutoCameraPadView
@interface NarutoCamDisplayLinkProxy : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL selector;
- (void)onDisplayLink:(CADisplayLink*)link;
@end

@implementation NarutoCamDisplayLinkProxy
- (void)onDisplayLink:(CADisplayLink*)link {
    id t = self.target;
    if (t && self.selector) {
        ((void (*)(id, SEL, CADisplayLink*))objc_msgSend)(t, self.selector, link);
    }
}
@end

// v23.16 Pro Swipe-to-Right-Stick Camera (ported from Better xCloud Thunder FPS + AnyPS5 + Yuzu MousePanning):
// - 60Hz CADisplayLink synced to VSync (replaces drifty NSTimer)
// - Full 120Hz UIEvent coalescedTouchesForTouch accumulation (zero lost flick pixels)
// - Clamped delta carry-over bank (fast swipes turn proportional distance, instant reversal flush)
// - Pre-deadzone raw velocity smoothing + Xbox 360 anti-deadzone counterweight (0.265 = 8689/32767)
// - Clean constant X:Y ratio (1.0 : 0.78), zero discontinuous axis lock, instant 0 on finger lift.
@interface NarutoCameraPadView : UIView
- (void)resetCameraPad;
@end

@implementation NarutoCameraPadView {
    UITouch* _camTouch;
    CGPoint _lastPt;
    CADisplayLink* _displayLink;
    CFTimeInterval _lastTickTime;
    float _remDx;
    float _remDy;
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
- (void)willMoveToSuperview:(UIView*)newSuperview {
    if (!newSuperview) {
        [self resetCameraPad];
    }
    [super willMoveToSuperview:newSuperview];
}
- (void)dealloc {
    if (_displayLink) {
        [_displayLink invalidate];
        _displayLink = nil;
    }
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
    return (point.x >= self.bounds.size.width * 0.38) && CGRectContainsPoint(self.bounds, point);
}
- (void)stopDisplayLink {
    if (_displayLink) {
        [_displayLink invalidate];
        _displayLink = nil;
    }
}
- (void)startDisplayLinkIfNeeded {
    if (_displayLink) return;
    NarutoCamDisplayLinkProxy* proxy = [NarutoCamDisplayLinkProxy new];
    proxy.target = self;
    proxy.selector = @selector(onCameraDisplayLink:);
    CADisplayLink* dl = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(onDisplayLink:)];
    if (@available(iOS 15.0, *)) {
        dl.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 60.0f, 60.0f);
    } else {
        dl.preferredFramesPerSecond = 60;
    }
    [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    _displayLink = dl;
    _lastTickTime = CACurrentMediaTime();
}
- (void)resetCameraPad {
    _camTouch = nil;
    _remDx = 0.0f;
    _remDy = 0.0f;
    _velX = 0.0f;
    _velY = 0.0f;
    [self stopDisplayLink];
    vpadSetAxis(2, 0.0f);
    vpadSetAxis(3, 0.0f);
}
- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_camTouch) return;
    UITouch* t = pickFreshTouch(touches);
    if (!t) return;
    _camTouch = t;
    _lastPt = [t locationInView:self];
    _remDx = 0.0f;
    _remDy = 0.0f;
    _velX = 0.0f;
    _velY = 0.0f;
    vpadSetAxis(2, 0.0f);
    vpadSetAxis(3, 0.0f);
    [self startDisplayLinkIfNeeded];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if (!_camTouch || ![touches containsObject:_camTouch]) return;

    constexpr float kVertScale = 0.78f;     // Better xCloud Thunder FPS X:Y ratio (18:14)
    constexpr float kNoisePts = 0.18f;      // Sub-pixel thumb tremor gate
    constexpr float kMaxBankPts = 32.0f;    // Clamped carry-over (~2.2 frames at full speed)

    float sumDx = 0.0f;
    float sumDy = 0.0f;
    NSArray<UITouch*>* coalesced = event ? [event coalescedTouchesForTouch:_camTouch] : nil;
    if (coalesced && coalesced.count > 0) {
        for (UITouch* ct in coalesced) {
            CGPoint pt = [ct locationInView:self];
            float dx = static_cast<float>(pt.x - _lastPt.x);
            float dy = static_cast<float>(pt.y - _lastPt.y);
            _lastPt = pt;
            if (std::hypot(dx, dy) <= 320.0f) {
                sumDx += dx;
                sumDy += dy;
            }
        }
    } else {
        CGPoint pt = [_camTouch locationInView:self];
        float dx = static_cast<float>(pt.x - _lastPt.x);
        float dy = static_cast<float>(pt.y - _lastPt.y);
        _lastPt = pt;
        if (std::hypot(dx, dy) <= 320.0f) {
            sumDx = dx;
            sumDy = dy;
        }
    }

    if (std::hypot(sumDx, sumDy) <= kNoisePts) return;

    const float sy = sumDy * kVertScale;
    // Instant direction reversal flush: zero rubber-band lag when flicking left <-> right
    if (_remDx * sumDx < 0.0f) _remDx = 0.0f;
    if (_remDy * sy < 0.0f) _remDy = 0.0f;
    if (_velX * sumDx < 0.0f) _velX = 0.0f;
    if (_velY * sy < 0.0f) _velY = 0.0f;

    _remDx += sumDx;
    _remDy += sy;
    const float bmag = std::hypot(_remDx, _remDy);
    if (bmag > kMaxBankPts) {
        const float s = kMaxBankPts / bmag;
        _remDx *= s;
        _remDy *= s;
    }
}
- (void)onCameraDisplayLink:(CADisplayLink*)link {
    if (!_camTouch) {
        [self resetCameraPad];
        return;
    }
    CFTimeInterval now = (link && link.timestamp > 0.0) ? link.timestamp : CACurrentMediaTime();
    float dt = static_cast<float>(now - _lastTickTime);
    _lastTickTime = now;
    dt = std::clamp(dt, 1.0f / 120.0f, 1.0f / 20.0f);

    float userSens = 1.00f;
    {
        VPadLockGuard lock(g_vpadMtx);
        userSens = static_cast<float>(activeProfileLocked().cameraSensitivity);
    }

    // Xbox 360 standard right-stick deadzone = 8689 / 32767 = 0.265
    constexpr float kFullSpeedPtsPerSec = 840.0f; // 14 pt/frame @ 60Hz (sens=1.0) -> 100% stick
    constexpr float kAntiDeadzone = 0.265f;       // Clears Xbox 360 XInput right-stick deadzone immediately
    constexpr float kNoisePts = 0.18f;
    constexpr float kStopVelPtsPerSec = 26.0f;    // ~0.43 pt/frame stop floor
    constexpr float kCurve = 0.90f;               // Responsive near-linear 3rd-person curve

    const float fullVel = kFullSpeedPtsPerSec / std::max(0.30f, userSens);
    const float cap = fullVel * dt;
    const float rmag = std::hypot(_remDx, _remDy);

    if (rmag > kNoisePts) {
        const float take = std::min(rmag, cap);
        const float nx = _remDx / rmag;
        const float ny = _remDy / rmag;
        _remDx -= nx * take;
        _remDy -= ny * take;

        const float instVx = (nx * take) / dt;
        const float instVy = (ny * take) / dt;
        // Fast attack low-pass on raw velocity (tau=12ms -> ~75% response on first frame)
        const float alpha = 1.0f - std::exp(-dt / 0.012f);
        _velX += (instVx - _velX) * alpha;
        _velY += (instVy - _velY) * alpha;
    } else {
        _remDx = 0.0f;
        _remDy = 0.0f;
        // Smooth velocity decay when paused on glass (bridges 16ms jitter, stops cleanly in ~3 frames)
        const float decay = std::exp(-dt / 0.026f);
        _velX *= decay;
        _velY *= decay;
    }

    const float vmag = std::hypot(_velX, _velY);
    float outX = 0.0f;
    float outY = 0.0f;
    if (vmag > kStopVelPtsPerSec) {
        const float excess = vmag - kStopVelPtsPerSec;
        const float norm = std::clamp(excess / std::max(60.0f, fullVel - kStopVelPtsPerSec), 0.0f, 1.0f);
        const float entry = std::min(excess / 35.0f, 1.0f);
        const float magOut = entry * (kAntiDeadzone + (1.0f - kAntiDeadzone) * std::pow(norm, kCurve));
        outX = (_velX / vmag) * magOut;
        outY = (_velY / vmag) * magOut;
    } else {
        _velX = 0.0f;
        _velY = 0.0f;
    }

    vpadSetAxis(2, std::clamp(outX, -1.0f, 1.0f));
    vpadSetAxis(3, std::clamp(outY, -1.0f, 1.0f));
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_camTouch && [touches containsObject:_camTouch]) {
        [self resetCameraPad];
    }
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_camTouch && [touches containsObject:_camTouch]) {
        [self resetCameraPad];
    }
}
@end

// Pro Button: TRUE multitouch (exclusiveTouch=NO), crisp inner rim, hybrid latch indicator, zero shadowRadius
@interface NarutoCustomButton : UIView
@property (nonatomic, assign) int ctlId;
@property (nonatomic, weak) id<NarutoVPadEditDelegate> editDelegate;
- (instancetype)initWithControlId:(int)ctlId;
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing;
- (void)forceRelease;
@end

@implementation NarutoCustomButton {
    CALayer* _innerRim;
    CALayer* _latchDot;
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
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        self.layer.shadowOpacity = 0.0f;
        self.layer.shadowRadius = 0.0f;
        self.layer.masksToBounds = NO;  // v21.0: avoids CoreAnimation offscreen clipping pass on buttons

        _innerRim = [CALayer layer];
        _innerRim.backgroundColor = [UIColor clearColor].CGColor;
        _innerRim.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
        _innerRim.borderWidth = 0.9;
        [self.layer addSublayer:_innerRim];

        _latchDot = [CALayer layer];
        _latchDot.hidden = YES;
        [self.layer addSublayer:_latchDot];

        _titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLbl.textAlignment = NSTextAlignmentCenter;
        _titleLbl.adjustsFontSizeToFitWidth = YES;
        _titleLbl.minimumScaleFactor = 0.65;
        _titleLbl.userInteractionEnabled = NO;
        [self addSubview:_titleLbl];
    }
    return self;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if (_editing) return CGRectContainsPoint(self.bounds, point);
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (_cfg.shape == 0 && std::fabs(w - h) < 4.0) {
        CGFloat r = std::min(w, h) * 0.5 + 6.0;
        CGFloat dx = point.x - w * 0.5;
        CGFloat dy = point.y - h * 0.5;
        return (dx * dx + dy * dy) <= (r * r);
    }
    return CGRectContainsPoint(CGRectInset(self.bounds, -5.0, -5.0), point);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _titleLbl.frame = CGRectInset(b, 4, 2);
    CGFloat minDim = std::min(b.size.width, b.size.height);
    CGFloat cr = (_cfg.shape == 0) ? (minDim * 0.5) : std::min((CGFloat)10.0, minDim * 0.28);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.cornerRadius = cr;
    CGRect rimRect = CGRectInset(b, 3.0, 3.0);
    _innerRim.frame = rimRect;
    _innerRim.cornerRadius = std::max((CGFloat)2.0, cr - 3.0);
    _latchDot.frame = CGRectMake(b.size.width * 0.5 - 3.0, 5.0, 6.0, 6.0);
    _latchDot.cornerRadius = 3.0;
    [CATransaction commit];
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
        self.layer.transform = CATransform3DIdentity;
    } else if (active) {
        self.backgroundColor = [accent colorWithAlphaComponent:_latched ? 0.52 : 0.66];
        self.layer.borderColor = (_latched ? [UIColor whiteColor] : accent).CGColor;
        self.layer.borderWidth = 2.2;
        self.layer.transform = _pressed ? CATransform3DMakeScale(0.94, 0.94, 1.0) : CATransform3DIdentity;
    } else {
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:0.56];
        self.layer.borderColor = [accent colorWithAlphaComponent:0.86].CGColor;
        self.layer.borderWidth = isFaceButtonId(_ctlId) || isTriggerButtonId(_ctlId) ? 1.8 : 1.4;
        self.layer.transform = CATransform3DIdentity;
    }
    _latchDot.hidden = !_latched;
    _latchDot.backgroundColor = [UIColor whiteColor].CGColor;
    [CATransaction commit];
    _titleLbl.textColor = active ? [UIColor whiteColor] : [UIColor colorWithWhite:0.97 alpha:0.96];
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing {
    _cfg = cfg;
    _selected = selected;
    _editing = editing;

    self.hidden = (!editing && cfg.hidden);
    self.alpha = (editing && cfg.hidden) ? 0.24 : cfg.itemAlpha;

    NSString* label = actionLabel(cfg.action);
    CGFloat fsize = 13.5;
    if (_ctlId == VPAD_CTL_X || _ctlId == VPAD_CTL_A) fsize = 25.0;
    else if (isFaceButtonId(_ctlId)) fsize = 22.0;
    else if (isTriggerButtonId(_ctlId)) fsize = 17.0;
    else if (_ctlId == VPAD_CTL_LB || _ctlId == VPAD_CTL_RB) fsize = 15.0;
    else if (cfg.action == VPAD_ACT_GP_START) { label = @"START"; fsize = 11.5; }
    else if (cfg.action == VPAD_ACT_GP_BACK)  { label = @"MAP";   fsize = 11.5; }
    else if (_ctlId == VPAD_CTL_L3 || _ctlId == VPAD_CTL_R3) fsize = 11.5;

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
    if (_activeTouch) return;
    UITouch* t = pickFreshTouch(touches);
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
        [[NarutoGameRumbleBridge shared] tapLight];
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
    if (!_activeTouch || ![touches containsObject:_activeTouch]) return;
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
    (void)event;
    if (_activeTouch && ![touches containsObject:_activeTouch]) return;
    if (_editing) {
        _activeTouch = nil;
        return;
    }
    [self forceRelease];
}

@end

// Pro Analog Stick: TRUE multitouch (exclusiveTouch=NO), static compass ticks (built once), zero shadowRadius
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
    CAShapeLayer* _ticksLayer;
    CALayer* _knobLayer;
    CALayer* _knobCoreLayer;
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
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        self.backgroundColor = [UIColor clearColor];

        _ringLayer = [CALayer layer];
        _ringLayer.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.09 alpha:0.44].CGColor;
        _ringLayer.borderWidth = 1.8;
        _ringLayer.shadowOpacity = 0.0f;
        _ringLayer.shadowRadius = 0.0f;
        [self.layer addSublayer:_ringLayer];

        _ticksLayer = [CAShapeLayer layer];
        _ticksLayer.fillColor = nil;
        _ticksLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        _ticksLayer.lineWidth = 1.4;
        _ticksLayer.lineCap = kCALineCapRound;
        [self.layer addSublayer:_ticksLayer];

        _knobLayer = [CALayer layer];
        _knobLayer.borderWidth = 2.0;
        _knobLayer.shadowOpacity = 0.0f;
        _knobLayer.shadowRadius = 0.0f;
        [self.layer addSublayer:_knobLayer];

        _knobCoreLayer = [CALayer layer];
        _knobCoreLayer.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        _knobCoreLayer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        _knobCoreLayer.borderWidth = 1.0;
        [_knobLayer addSublayer:_knobCoreLayer];
    }
    return self;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if (_editing) return CGRectContainsPoint(self.bounds, point);
    CGFloat r = std::min(self.bounds.size.width, self.bounds.size.height) * 0.5 + 4.0;
    CGFloat dx = point.x - self.bounds.size.width * 0.5;
    CGFloat dy = point.y - self.bounds.size.height * 0.5;
    return (dx * dx + dy * dy) <= (r * r);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat minDim = std::min(b.size.width, b.size.height);
    if (minDim < 10.0) return;
    CGFloat cx = b.size.width * 0.5;
    CGFloat cy = b.size.height * 0.5;
    CGFloat rOuter = minDim * 0.5 - 5.0;
    CGFloat rInner = minDim * 0.5 - 12.0;
    CGFloat knobDim = minDim * 0.42;
    CGFloat coreDim = knobDim * 0.48;

    UIBezierPath* ticks = [UIBezierPath bezierPath];
    // 4 crisp directional compass ticks (N/S/E/W) — static, never rebuilt on touch move
    [ticks moveToPoint:CGPointMake(cx, cy - rOuter)]; [ticks addLineToPoint:CGPointMake(cx, cy - rInner)];
    [ticks moveToPoint:CGPointMake(cx, cy + rOuter)]; [ticks addLineToPoint:CGPointMake(cx, cy + rInner)];
    [ticks moveToPoint:CGPointMake(cx - rOuter, cy)]; [ticks addLineToPoint:CGPointMake(cx - rInner, cy)];
    [ticks moveToPoint:CGPointMake(cx + rOuter, cy)]; [ticks addLineToPoint:CGPointMake(cx + rInner, cy)];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _ringLayer.frame = b;
    _ringLayer.cornerRadius = (_cfg.shape == 0) ? (minDim * 0.5) : std::min((CGFloat)18.0, minDim * 0.25);
    _ticksLayer.frame = b;
    _ticksLayer.path = ticks.CGPath;
    _knobLayer.bounds = CGRectMake(0, 0, knobDim, knobDim);
    _knobLayer.cornerRadius = knobDim * 0.5;
    _knobCoreLayer.frame = CGRectMake((knobDim - coreDim) * 0.5, (knobDim - coreDim) * 0.5, coreDim, coreDim);
    _knobCoreLayer.cornerRadius = coreDim * 0.5;
    if (!_activeTouch) {
        _originInSelf = CGPointMake(cx, cy);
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
        : [accent colorWithAlphaComponent:0.80].CGColor;
    _ringLayer.borderWidth = (editing && selected) ? 2.4 : 1.8;
    _ticksLayer.strokeColor = [accent colorWithAlphaComponent:0.35].CGColor;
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
    CGPoint prevPos = _knobLayer.position;
    if (std::fabs(knobPt.x - prevPos.x) >= 0.5 || std::fabs(knobPt.y - prevPos.y) >= 0.5) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _knobLayer.position = knobPt;
        [CATransaction commit];
    }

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
        if (_ctlId == VPAD_CTL_RSTICK) {
            scaled = std::pow(scaled, 1.45f);
        }
        float outX = static_cast<float>(nx / std::max((CGFloat)0.001, (CGFloat)mag)) * scaled;
        float outY = static_cast<float>(ny / std::max((CGFloat)0.001, (CGFloat)mag)) * scaled;
        vpadSetAxis(_axisX, outX);
        vpadSetAxis(_axisY, outY);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_activeTouch) return;
    UITouch* t = pickFreshTouch(touches);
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
    if (!_activeTouch || ![touches containsObject:_activeTouch]) return;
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

// Real Console Cross (+) D-Pad: precision sculpted vector cross, individual arm highlights,
// subtle center pivot dimple, TRUE multitouch (exclusiveTouch=NO), zero shadowRadius.
@interface NarutoCustomDpad : UIView
@property (nonatomic, assign) int ctlId;
@property (nonatomic, weak) id<NarutoVPadEditDelegate> editDelegate;
- (instancetype)initWithControlId:(int)ctlId;
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)selected editing:(BOOL)editing;
- (void)resetHat;
@end

@implementation NarutoCustomDpad {
    CAShapeLayer* _crossLayer;
    CAShapeLayer* _armHi[4];    // Up, Down, Left, Right highlight segments
    CAShapeLayer* _chevrons[4]; // Clean vector directional chevrons
    CALayer* _pivotDot;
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
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        self.backgroundColor = [UIColor clearColor];

        _crossLayer = [CAShapeLayer layer];
        _crossLayer.fillColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:0.62].CGColor;
        _crossLayer.lineWidth = 1.6;
        _crossLayer.lineJoin = kCALineJoinRound;
        _crossLayer.shadowOpacity = 0.0f;
        _crossLayer.shadowRadius = 0.0f;
        [self.layer addSublayer:_crossLayer];

        for (int i = 0; i < 4; ++i) {
            CAShapeLayer* hi = [CAShapeLayer layer];
            hi.opacity = 0.0f;
            hi.strokeColor = nil;
            [self.layer addSublayer:hi];
            _armHi[i] = hi;

            CAShapeLayer* ch = [CAShapeLayer layer];
            ch.fillColor = nil;
            ch.strokeColor = [UIColor colorWithWhite:0.92 alpha:0.86].CGColor;
            ch.lineWidth = 1.9;
            ch.lineCap = kCALineCapRound;
            ch.lineJoin = kCALineJoinRound;
            [self.layer addSublayer:ch];
            _chevrons[i] = ch;
        }

        _pivotDot = [CALayer layer];
        _pivotDot.backgroundColor = [UIColor colorWithWhite:0.03 alpha:0.55].CGColor;
        _pivotDot.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        _pivotDot.borderWidth = 1.0;
        [self.layer addSublayer:_pivotDot];
    }
    return self;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if (_editing) return CGRectContainsPoint(self.bounds, point);
    CGFloat r = std::min(self.bounds.size.width, self.bounds.size.height) * 0.5 + 6.0;
    CGFloat dx = point.x - self.bounds.size.width * 0.5;
    CGFloat dy = point.y - self.bounds.size.height * 0.5;
    return (dx * dx + dy * dy) <= (r * r);
}

- (CGPathRef)buildCrossPathInBounds:(CGRect)b {
    CGFloat w = b.size.width;
    CGFloat h = b.size.height;
    CGFloat s = std::min(w, h);
    CGFloat ox = (w - s) * 0.5;
    CGFloat oy = (h - s) * 0.5;
    CGFloat arm = s * 0.34;
    CGFloat a0 = (s - arm) * 0.5;
    CGFloat a1 = a0 + arm;
    CGFloat r = std::min((CGFloat)7.0, arm * 0.24);

    // 12-vertex sculpted console cross (+) with rounded outer corners
    CGPoint p[12] = {
        {ox + a0, oy},         // 0: top-left
        {ox + a1, oy},         // 1: top-right
        {ox + a1, oy + a0},    // 2: inner top-right
        {ox + s,  oy + a0},    // 3: right-top
        {ox + s,  oy + a1},    // 4: right-bottom
        {ox + a1, oy + a1},    // 5: inner bottom-right
        {ox + a1, oy + s},     // 6: bottom-right
        {ox + a0, oy + s},     // 7: bottom-left
        {ox + a0, oy + a1},    // 8: inner bottom-left
        {ox,      oy + a1},    // 9: left-bottom
        {ox,      oy + a0},    // 10: left-top
        {ox + a0, oy + a0},    // 11: inner top-left
    };

    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, nullptr, (p[11].x + p[0].x) * 0.5, (p[11].y + p[0].y) * 0.5);
    for (int i = 0; i < 12; ++i) {
        CGPoint curr = p[i];
        CGPoint next = p[(i + 1) % 12];
        bool isInner = (i == 2 || i == 5 || i == 8 || i == 11);
        CGFloat rad = isInner ? (r * 0.55) : r;
        CGPathAddArcToPoint(path, nullptr, curr.x, curr.y, next.x, next.y, rad);
    }
    CGPathCloseSubpath(path);
    return path;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat w = b.size.width;
    CGFloat h = b.size.height;
    CGFloat s = std::min(w, h);
    if (s < 16.0) return;

    CGFloat ox = (w - s) * 0.5;
    CGFloat oy = (h - s) * 0.5;
    CGFloat arm = s * 0.34;
    CGFloat a0 = (s - arm) * 0.5;
    CGFloat a1 = a0 + arm;
    CGFloat pad = 2.5;
    CGFloat cr = std::min((CGFloat)6.0, arm * 0.22);

    CGPathRef crossPath = [self buildCrossPathInBounds:b];

    // Arm highlight rects: Up, Down, Left, Right
    CGRect hiRects[4] = {
        CGRectMake(ox + a0 + pad, oy + pad, arm - pad * 2, a0 - pad),
        CGRectMake(ox + a0 + pad, oy + a1,  arm - pad * 2, a0 - pad),
        CGRectMake(ox + pad,      oy + a0 + pad, a0 - pad, arm - pad * 2),
        CGRectMake(ox + a1,       oy + a0 + pad, a0 - pad, arm - pad * 2),
    };

    // Clean minimalist chevrons centered on each arm
    CGFloat cx = w * 0.5;
    CGFloat cy = h * 0.5;
    CGFloat armCenter = a0 * 0.52;
    CGFloat chW = arm * 0.23;
    CGFloat chH = arm * 0.14;

    UIBezierPath* chPaths[4];
    // Up chevron
    chPaths[0] = [UIBezierPath bezierPath];
    [chPaths[0] moveToPoint:CGPointMake(cx - chW, oy + armCenter + chH)];
    [chPaths[0] addLineToPoint:CGPointMake(cx, oy + armCenter - chH)];
    [chPaths[0] addLineToPoint:CGPointMake(cx + chW, oy + armCenter + chH)];
    // Down chevron
    chPaths[1] = [UIBezierPath bezierPath];
    [chPaths[1] moveToPoint:CGPointMake(cx - chW, oy + s - armCenter - chH)];
    [chPaths[1] addLineToPoint:CGPointMake(cx, oy + s - armCenter + chH)];
    [chPaths[1] addLineToPoint:CGPointMake(cx + chW, oy + s - armCenter - chH)];
    // Left chevron
    chPaths[2] = [UIBezierPath bezierPath];
    [chPaths[2] moveToPoint:CGPointMake(ox + armCenter + chH, cy - chW)];
    [chPaths[2] addLineToPoint:CGPointMake(ox + armCenter - chH, cy)];
    [chPaths[2] addLineToPoint:CGPointMake(ox + armCenter + chH, cy + chW)];
    // Right chevron
    chPaths[3] = [UIBezierPath bezierPath];
    [chPaths[3] moveToPoint:CGPointMake(ox + s - armCenter - chH, cy - chW)];
    [chPaths[3] addLineToPoint:CGPointMake(ox + s - armCenter + chH, cy)];
    [chPaths[3] addLineToPoint:CGPointMake(ox + s - armCenter - chH, cy + chW)];

    CGFloat dotD = arm * 0.44;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _crossLayer.frame = b;
    _crossLayer.path = crossPath;
    for (int i = 0; i < 4; ++i) {
        _armHi[i].frame = b;
        _armHi[i].path = [UIBezierPath bezierPathWithRoundedRect:hiRects[i] cornerRadius:cr].CGPath;
        _chevrons[i].frame = b;
        _chevrons[i].path = chPaths[i].CGPath;
    }
    _pivotDot.frame = CGRectMake(cx - dotD * 0.5, cy - dotD * 0.5, dotD, dotD);
    _pivotDot.cornerRadius = dotD * 0.5;
    [CATransaction commit];
    CGPathRelease(crossPath);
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
    _crossLayer.strokeColor = (editing && selected)
        ? [UIColor whiteColor].CGColor
        : [accent colorWithAlphaComponent:0.84].CGColor;
    _crossLayer.lineWidth = (editing && selected) ? 2.3 : 1.6;
    for (int i = 0; i < 4; ++i) {
        _armHi[i].fillColor = [accent colorWithAlphaComponent:0.55].CGColor;
    }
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

    bool active[4] = {
        (mask & SDL_HAT_UP) != 0,
        (mask & SDL_HAT_DOWN) != 0,
        (mask & SDL_HAT_LEFT) != 0,
        (mask & SDL_HAT_RIGHT) != 0,
    };
    CGColorRef hiStroke = [UIColor whiteColor].CGColor;
    CGColorRef loStroke = [UIColor colorWithWhite:0.90 alpha:0.82].CGColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (int i = 0; i < 4; ++i) {
        _armHi[i].opacity = active[i] ? 1.0f : 0.0f;
        _chevrons[i].strokeColor = active[i] ? hiStroke : loStroke;
    }
    [CATransaction commit];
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
    CGFloat dz = std::min(cx, cy) * 0.20;
    if (std::hypot(dx, dy) < dz) {
        [self applyHatMask:SDL_HAT_CENTERED];
        return;
    }
    // Crisp 4-way dominant-axis D-Pad: eliminates accidental double-axis diagonal glitches
    Uint8 mask = SDL_HAT_CENTERED;
    if (std::fabs(dx) >= std::fabs(dy)) {
        mask = (dx < 0.0) ? SDL_HAT_LEFT : SDL_HAT_RIGHT;
    } else {
        mask = (dy < 0.0) ? SDL_HAT_UP : SDL_HAT_DOWN;
    }
    if (mask != _hatMask && mask != SDL_HAT_CENTERED) {
        [[NarutoGameRumbleBridge shared] tapLight];
    }
    [self applyHatMask:mask];
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (_activeTouch) return;
    UITouch* t = pickFreshTouch(touches);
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
    if (!_activeTouch || ![touches containsObject:_activeTouch]) return;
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
@property (nonatomic, strong) UIButton* metalFxBtn;
@property (nonatomic, strong) UIButton* fpsMeterBtn;
@property (nonatomic, strong) UIButton* metalHudBtn;
@property (nonatomic, strong) UISlider* scaleSlider;
@property (nonatomic, strong) UISlider* itemAlphaSlider;
@property (nonatomic, strong) UISlider* masterAlphaSlider;
@property (nonatomic, strong) UILabel* auxSliderLbl;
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
        // Pro Large Ergonomic Size Hierarchy v10 (pt) for iPhone 17 landscape
        _baseSizes[VPAD_CTL_LSTICK] = CGSizeMake(140, 140);
        _baseSizes[VPAD_CTL_RSTICK] = CGSizeMake(112, 112);
        _baseSizes[VPAD_CTL_DPAD]   = CGSizeMake(104, 104);
        _baseSizes[VPAD_CTL_X]      = CGSizeMake(62,  62); // Main Attack
        _baseSizes[VPAD_CTL_A]      = CGSizeMake(62,  62); // Jump
        _baseSizes[VPAD_CTL_Y]      = CGSizeMake(58,  58); // Heavy Attack
        _baseSizes[VPAD_CTL_B]      = CGSizeMake(58,  58); // Grab / Interact
        _baseSizes[VPAD_CTL_LT]     = CGSizeMake(78,  40); // Chakra / Jutsu
        _baseSizes[VPAD_CTL_RT]     = CGSizeMake(74,  38); // Sprint / Dash / Sub
        _baseSizes[VPAD_CTL_LB]     = CGSizeMake(70,  36); // Block / Guard
        _baseSizes[VPAD_CTL_RB]     = CGSizeMake(68,  36); // Shuriken
        _baseSizes[VPAD_CTL_L3]     = CGSizeMake(48,  28);
        _baseSizes[VPAD_CTL_R3]     = CGSizeMake(48,  28);
        _baseSizes[VPAD_CTL_START]  = CGSizeMake(62,  26);
        _baseSizes[VPAD_CTL_BACK]   = CGSizeMake(58,  26);

        [self buildUI];

        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(onSystemLayoutEvent:) name:UIDeviceOrientationDidChangeNotification object:nil];
        [nc addObserver:self selector:@selector(onSystemLayoutEvent:) name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(onSystemLayoutEvent:) name:GCControllerDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(onAppBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppResignOrBackground:) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppResignOrBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        if (@available(iOS 13.0, *)) {
            [nc addObserver:self selector:@selector(onAppResignOrBackground:) name:UISceneWillDeactivateNotification object:nil];
            [nc addObserver:self selector:@selector(onAppResignOrBackground:) name:UISceneDidEnterBackgroundNotification object:nil];
            [nc addObserver:self selector:@selector(onAppBecomeActive:) name:UISceneDidActivateNotification object:nil];
        }
        [nc addObserver:self selector:@selector(onExternalTogglesChanged:) name:@"NarutoIosTogglesDidChangeNotification" object:nil];
    }
    return self;
}

- (void)onSystemLayoutEvent:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshAll];
    });
}

- (void)onExternalTogglesChanged:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self syncControlsToSelected];
    });
}

- (void)onAppBecomeActive:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].idleTimerDisabled = YES;
    });
}

- (void)onAppResignOrBackground:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [self releaseAllControls];
    });
}

- (UIButton*)makePill:(NSString*)title frame:(CGRect)frame color:(UIColor*)color action:(SEL)sel compact:(BOOL)compact {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = frame;
    b.exclusiveTouch = NO;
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

    // Clean Centered Top Pill: PAD | EDIT (sits cleanly between MAP and START, clear of Metal HUD)
    self.topToolbar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 96, 24)];
    self.topToolbar.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.74];
    self.topToolbar.layer.cornerRadius = 12.0;
    self.topToolbar.layer.borderWidth = 1.0;
    self.topToolbar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
    self.topToolbar.exclusiveTouch = NO;

    self.toggleBtn = [self makePill:@"PAD"  frame:CGRectMake(2,  1, 44, 22)
                              color:[UIColor colorWithWhite:0.94 alpha:0.95] action:@selector(onTogglePad) compact:YES];
    self.studioBtn = [self makePill:@"EDIT" frame:CGRectMake(48, 1, 46, 22)
                              color:hueColor(0, 0.96) action:@selector(onToggleStudio) compact:YES];
    [self.topToolbar addSubview:self.toggleBtn];
    [self.topToolbar addSubview:self.studioBtn];
    [self.containerView addSubview:self.topToolbar];

    // Full multi-row Studio Customizer & A19 Display Settings bar
    CGFloat pw = 620, ph = 148;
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

    // Row 2 (y = 40)
    self.toggleModeBtn = [self makePill:@"Hyb:ON"   frame:CGRectMake(8,   40, 74, 26)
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
    self.scaleSlider.minimumValue = 0.55f; self.scaleSlider.maximumValue = 2.2f;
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

    self.auxSliderLbl = [[UILabel alloc] initWithFrame:CGRectMake(374, 76, 32, 22)];
    self.auxSliderLbl.text = @"Sens"; self.auxSliderLbl.textColor = [UIColor cyanColor];
    self.auxSliderLbl.font = [UIFont boldSystemFontOfSize:10];
    self.deadzoneSlider = [[UISlider alloc] initWithFrame:CGRectMake(406, 72, 82, 30)];
    self.deadzoneSlider.minimumValue = 0.3f; self.deadzoneSlider.maximumValue = 3.0f;
    [self.deadzoneSlider addTarget:self action:@selector(onDeadzoneChanged:) forControlEvents:UIControlEventValueChanged];

    UIButton* saveBtn = [self makePill:@"Save & Exit" frame:CGRectMake(496, 74, 116, 28)
                                 color:[UIColor greenColor] action:@selector(onSaveAndExit) compact:NO];

    // Divider + Row 4 (y = 114): Live A19 MetalFX, FPS Meter & Apple Metal HUD toggles
    UIView* gfxDiv = [[UIView alloc] initWithFrame:CGRectMake(10, 108, 600, 1)];
    gfxDiv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    UILabel* lGfx = [[UILabel alloc] initWithFrame:CGRectMake(10, 114, 66, 26)];
    lGfx.text = @"A19 GFX:";
    lGfx.textColor = hueColor(0, 1.0);
    lGfx.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightBold];
    self.metalFxBtn  = [self makePill:@"MFX: OFF"     frame:CGRectMake(80,  114, 170, 26)
                                color:[UIColor cyanColor] action:@selector(onToggleMetalFx) compact:NO];
    self.fpsMeterBtn = [self makePill:@"FPS: ON"      frame:CGRectMake(258, 114, 170, 26)
                                color:hueColor(3, 1.0) action:@selector(onToggleFpsMeter) compact:NO];
    self.metalHudBtn = [self makePill:@"MTL HUD: OFF" frame:CGRectMake(436, 114, 176, 26)
                                color:hueColor(0, 1.0) action:@selector(onToggleMetalHud) compact:NO];

    for (UIView* sub in @[
        self.ctlPickerBtn, self.bindBtn, self.shapeBtn, self.colorBtn, self.infoLbl,
        self.toggleModeBtn, self.hideCtlBtn, self.lockCtlBtn,
        self.snapBtn, self.dynStickBtn, self.camSwipeBtn, self.hapticBtn, resetBtn,
        lSz, self.scaleSlider, lIA, self.itemAlphaSlider, lMA, self.masterAlphaSlider,
        self.auxSliderLbl, self.deadzoneSlider, saveBtn,
        gfxDiv, lGfx, self.metalFxBtn, self.fpsMeterBtn, self.metalHudBtn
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

    [self.camSwipeBtn setTitle:(p.cameraSwipeEnabled ? @"Cam:SWIPE" : @"Cam:STICK")
                      forState:UIControlStateNormal];
    [self.camSwipeBtn setTitleColor:(p.cameraSwipeEnabled ? [UIColor cyanColor] : hueColor(0, 1.0))
                           forState:UIControlStateNormal];
    [self.hapticBtn setTitle:(p.hapticsEnabled ? @"Vib:ON" : @"Vib:OFF") forState:UIControlStateNormal];
    const bool fxOn = vpadGetLiveToggle("naruto_ios_get_metalfx_enabled", 0) != 0;
    const bool fpsOn = vpadGetLiveToggle("naruto_ios_get_fps_meter_enabled", 1) != 0;
    const bool mhudOn = vpadGetLiveToggle("naruto_ios_get_metal_hud_enabled", 0) != 0;
    UIColor* dimCol = [UIColor colorWithWhite:0.62 alpha:1.0];
    UIColor* fxCol = fxOn ? [UIColor cyanColor] : dimCol;
    [self.metalFxBtn setTitle:(fxOn ? @"MFX: ON" : @"MFX: OFF") forState:UIControlStateNormal];
    [self.metalFxBtn setTitleColor:fxCol forState:UIControlStateNormal];
    self.metalFxBtn.layer.borderColor = [fxCol colorWithAlphaComponent:0.78].CGColor;
    [self.fpsMeterBtn setTitle:(fpsOn ? @"FPS: ON" : @"FPS: OFF") forState:UIControlStateNormal];
    [self.fpsMeterBtn setTitleColor:(fpsOn ? hueColor(3, 1.0) : dimCol) forState:UIControlStateNormal];
    self.fpsMeterBtn.layer.borderColor = [(fpsOn ? hueColor(3, 1.0) : dimCol) colorWithAlphaComponent:0.78].CGColor;
    [self.metalHudBtn setTitle:(mhudOn ? @"MTL HUD: ON" : @"MTL HUD: OFF") forState:UIControlStateNormal];
    [self.metalHudBtn setTitleColor:(mhudOn ? hueColor(0, 1.0) : dimCol) forState:UIControlStateNormal];
    self.metalHudBtn.layer.borderColor = [(mhudOn ? hueColor(0, 1.0) : dimCol) colorWithAlphaComponent:0.78].CGColor;

    self.scaleSlider.value = (float)ic.scale;
    self.itemAlphaSlider.value = (float)ic.itemAlpha;
    self.masterAlphaSlider.value = (float)p.masterOpacity;
    if (p.cameraSwipeEnabled) {
        self.auxSliderLbl.text = @"Sens";
        self.auxSliderLbl.textColor = [UIColor cyanColor];
        self.deadzoneSlider.minimumValue = 0.3f;
        self.deadzoneSlider.maximumValue = 3.0f;
        self.deadzoneSlider.value = (float)p.cameraSensitivity;
    } else {
        self.auxSliderLbl.text = @"DZ";
        self.auxSliderLbl.textColor = [UIColor whiteColor];
        self.deadzoneSlider.minimumValue = 0.0f;
        self.deadzoneSlider.maximumValue = 0.35f;
        self.deadzoneSlider.value = (float)p.stickDeadzone;
    }

    self.infoLbl.text = [NSString stringWithFormat:@"%@ • %@ • s:%.2f",
                         p.cameraSwipeEnabled ? [NSString stringWithFormat:@"SWP %.1fx", p.cameraSensitivity] : @"R-STICK",
                         [@(controlName(cIdx)) uppercaseString], ic.scale];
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
    if ([_views[VPAD_CTL_RSTICK] isKindOfClass:[NarutoCustomStick class]]) {
        [(NarutoCustomStick*)_views[VPAD_CTL_RSTICK] resetStick];
    }
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadProfile& p = activeProfileLocked();
        p.cameraSwipeEnabled = !p.cameraSwipeEnabled;
        if (!p.cameraSwipeEnabled) {
            // Switching to STICK mode ensures R-Stick is visible immediately
            p.items[VPAD_CTL_RSTICK].hidden = false;
        }
    }
    [self syncControlsToSelected];
    [self refreshAll];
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

- (void)onToggleMetalFx {
    int cur = vpadGetLiveToggle("naruto_ios_get_metalfx_enabled", 0);
    vpadSetLiveToggle("naruto_ios_set_metalfx_enabled", cur ? 0 : 1);
    [[NarutoGameRumbleBridge shared] tapLight];
    [self syncControlsToSelected];
}

- (void)onToggleFpsMeter {
    int cur = vpadGetLiveToggle("naruto_ios_get_fps_meter_enabled", 1);
    vpadSetLiveToggle("naruto_ios_set_fps_meter_enabled", cur ? 0 : 1);
    [[NarutoGameRumbleBridge shared] tapLight];
    [self syncControlsToSelected];
}

- (void)onToggleMetalHud {
    int cur = vpadGetLiveToggle("naruto_ios_get_metal_hud_enabled", 0);
    vpadSetLiveToggle("naruto_ios_set_metal_hud_enabled", cur ? 0 : 1);
    [[NarutoGameRumbleBridge shared] tapLight];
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
            std::clamp((CGFloat)sender.value, (CGFloat)0.55, (CGFloat)2.2);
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
        VPadProfile& p = activeProfileLocked();
        if (p.cameraSwipeEnabled) {
            p.cameraSensitivity = std::clamp((CGFloat)sender.value, (CGFloat)0.3, (CGFloat)3.0);
        } else {
            p.stickDeadzone = std::clamp((CGFloat)sender.value, (CGFloat)0.0, (CGFloat)0.35);
        }
    }
    [self syncControlsToSelected];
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

    self.topToolbar.center = CGPointMake(w * 0.5, topY + 13.0);

    CGFloat panelScale = (w < 636.0) ? std::max((CGFloat)0.55, (w - 16.0) / 620.0) : 1.0;
    self.studioPanel.transform = CGAffineTransformMakeScale(panelScale, panelScale);
    self.studioPanel.center = CGPointMake(w * 0.5, topY + 104.0 * panelScale);

    bool enabled = true;
    bool editing = false;
    bool showGrid = false;
    bool camSwipe = true;
    CGFloat masterOp = 0.72;
    VPadItemConfig snapCfg[VPAD_CTL_COUNT];
    {
        VPadLockGuard lock(g_vpadMtx);
        const VPadProfile& p = activeProfileLocked();
        enabled = p.enabled;
        editing = p.editMode;
        showGrid = p.editMode && p.snapToGrid;
        camSwipe = p.cameraSwipeEnabled;
        masterOp = p.masterOpacity;
        for (int i = 0; i < VPAD_CTL_COUNT; ++i) snapCfg[i] = p.items[i];
    }
    // Mutual exclusion: in SWIPE mode, Right Stick is automatically hidden (dim ghost in EDIT mode only)
    if (camSwipe) {
        snapCfg[VPAD_CTL_RSTICK].hidden = true;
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
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    // FPS HUD state is synchronized via NarutoIosTogglesDidChangeNotification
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
