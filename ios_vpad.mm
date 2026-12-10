#include <TargetConditionals.h>
#if TARGET_OS_IPHONE

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <SDL3/SDL.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <pthread.h>
#include <string>

namespace {

constexpr int kVPadConfigVersion = 4;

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
    bool toggleMode;
    int shape;      // 0 = circle/capsule, 1 = rounded rect
    int accentHue;  // 0 = orange, 1 = cyan, 2 = crimson, 3 = emerald, 4 = gold, 5 = slate
    int action;     // VPadActionKind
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
    CGFloat masterOpacity = 0.62;
    CGFloat stickDeadzone = 0.08;
    VPadItemConfig items[VPAD_CTL_COUNT];
};

struct VPadState {
    int activeSlot = 0; // 0 = Shinobi 2T, 1 = Claw 4F, 2 = Minimal
    VPadProfile slots[3];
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
            return 0; // circle or full capsule pill
        default:
            return 1;
    }
}

static int defaultHueFor(int idx) {
    switch (idx) {
        case VPAD_CTL_A:      return 3; // emerald (Jump / Dodge)
        case VPAD_CTL_B:      return 2; // crimson (Heavy / Throw)
        case VPAD_CTL_X:      return 1; // cyan (Quick Attack / Combo)
        case VPAD_CTL_Y:      return 4; // gold (Kunai / Special)
        case VPAD_CTL_LT:     return 1; // chakra cyan (Jutsu / Chakra)
        case VPAD_CTL_RT:     return 0; // guard orange (Block / Kawarimi)
        case VPAD_CTL_LSTICK: return 0; // naruto orange
        case VPAD_CTL_RSTICK: return 1; // subtle cyan
        default:              return 5; // clean slate
    }
}

// Slot 1 (Default): "Shinobi 2T" — Ergonomic 2-thumb layout tailored to Naruto: Rise of a Ninja.
// - Top HP/Chakra HUD (y=0.085..0.225) and bottom FPS HUD pill (x=0.50, y=0.93) are 100% unobstructed.
// - LT (Chakra/Jutsu) sits cleanly above Left Stick with Toggle ON so you can tap LT once,
//   form hand seals comfortably with BOTH sticks, and tap LT again to unleash the Jutsu.
// - RT (Block/Kawarimi) sits directly above X/Y for instant reflex blocking.
// - L3/R3 are hidden by default (double-tap Left/Right Stick still triggers L3/R3).
static VPadItemConfig defaultItemFor(int idx) {
    VPadItemConfig cfg{};
    cfg.itemAlpha = 1.0;
    cfg.hidden = false;
    cfg.locked = false;
    cfg.toggleMode = false;
    cfg.shape = defaultShapeFor(idx);
    cfg.accentHue = defaultHueFor(idx);
    cfg.action = defaultActionFor(idx);

    switch (idx) {
        case VPAD_CTL_LSTICK: cfg.nx = 0.125; cfg.ny = 0.720; cfg.scale = 1.00; break;
        case VPAD_CTL_DPAD:   cfg.nx = 0.275; cfg.ny = 0.780; cfg.scale = 1.00; cfg.itemAlpha = 0.85; break;
        case VPAD_CTL_LB:     cfg.nx = 0.080; cfg.ny = 0.280; cfg.scale = 0.95; cfg.itemAlpha = 0.82; break;
        case VPAD_CTL_LT:     cfg.nx = 0.095; cfg.ny = 0.430; cfg.scale = 1.00; cfg.toggleMode = true; break;
        case VPAD_CTL_RSTICK: cfg.nx = 0.695; cfg.ny = 0.780; cfg.scale = 1.00; cfg.itemAlpha = 0.90; break;
        case VPAD_CTL_Y:      cfg.nx = 0.865; cfg.ny = 0.470; cfg.scale = 1.00; break;
        case VPAD_CTL_X:      cfg.nx = 0.795; cfg.ny = 0.600; cfg.scale = 1.00; break;
        case VPAD_CTL_B:      cfg.nx = 0.935; cfg.ny = 0.600; cfg.scale = 1.00; break;
        case VPAD_CTL_A:      cfg.nx = 0.865; cfg.ny = 0.730; cfg.scale = 1.00; break;
        case VPAD_CTL_RT:     cfg.nx = 0.795; cfg.ny = 0.340; cfg.scale = 1.00; break;
        case VPAD_CTL_RB:     cfg.nx = 0.920; cfg.ny = 0.300; cfg.scale = 0.95; cfg.itemAlpha = 0.82; break;
        case VPAD_CTL_BACK:   cfg.nx = 0.390; cfg.ny = 0.042; cfg.scale = 1.00; cfg.itemAlpha = 0.78; break;
        case VPAD_CTL_START:  cfg.nx = 0.610; cfg.ny = 0.042; cfg.scale = 1.00; cfg.itemAlpha = 0.78; break;
        case VPAD_CTL_L3:     cfg.nx = 0.320; cfg.ny = 0.920; cfg.scale = 0.90; cfg.hidden = true; break;
        case VPAD_CTL_R3:     cfg.nx = 0.680; cfg.ny = 0.920; cfg.scale = 0.90; cfg.hidden = true; break;
        default:              cfg.nx = 0.500; cfg.ny = 0.500; cfg.scale = 1.00; break;
    }
    return cfg;
}

static void resetSlotLocked(int slotIdx) {
    slotIdx = std::clamp(slotIdx, 0, 2);
    VPadProfile& p = vpadState().slots[slotIdx];
    const char* defaultNames[3] = {"Shinobi 2T", "Claw 4F", "Minimal"};
    p.name = defaultNames[slotIdx];
    p.enabled = true;
    p.editMode = false;
    p.snapToGrid = true;
    p.gridStep = 0.02;
    p.dynamicLeftStick = false;
    p.dynamicRightStick = false;
    p.autoCenterStick = true;
    p.hapticsEnabled = true;
    p.masterOpacity = 0.62;
    p.stickDeadzone = 0.08;
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        p.items[i] = defaultItemFor(i);
    }

    if (slotIdx == 1) {
        // Slot 2: "Claw 4F" — 3/4-finger claw grip: LT/RT in instant HOLD mode at upper flanks below HP bars
        p.masterOpacity = 0.65;
        p.items[VPAD_CTL_LSTICK].nx = 0.125; p.items[VPAD_CTL_LSTICK].ny = 0.720; p.items[VPAD_CTL_LSTICK].scale = 1.05;
        p.items[VPAD_CTL_DPAD].nx   = 0.275; p.items[VPAD_CTL_DPAD].ny   = 0.780; p.items[VPAD_CTL_DPAD].scale   = 0.95;
        p.items[VPAD_CTL_LB].nx     = 0.075; p.items[VPAD_CTL_LB].ny     = 0.290; p.items[VPAD_CTL_LB].scale     = 0.95;
        p.items[VPAD_CTL_LT].nx     = 0.185; p.items[VPAD_CTL_LT].ny     = 0.290; p.items[VPAD_CTL_LT].scale     = 1.00;
        p.items[VPAD_CTL_LT].toggleMode = false;
        p.items[VPAD_CTL_RT].nx     = 0.805; p.items[VPAD_CTL_RT].ny     = 0.290; p.items[VPAD_CTL_RT].scale     = 1.00;
        p.items[VPAD_CTL_RB].nx     = 0.920; p.items[VPAD_CTL_RB].ny     = 0.290; p.items[VPAD_CTL_RB].scale     = 0.95;
        p.items[VPAD_CTL_RSTICK].nx = 0.690; p.items[VPAD_CTL_RSTICK].ny = 0.780; p.items[VPAD_CTL_RSTICK].scale = 1.00;
        p.items[VPAD_CTL_Y].nx      = 0.865; p.items[VPAD_CTL_Y].ny      = 0.480; p.items[VPAD_CTL_Y].scale      = 1.05;
        p.items[VPAD_CTL_X].nx      = 0.790; p.items[VPAD_CTL_X].ny      = 0.610; p.items[VPAD_CTL_X].scale      = 1.05;
        p.items[VPAD_CTL_B].nx      = 0.940; p.items[VPAD_CTL_B].ny      = 0.610; p.items[VPAD_CTL_B].scale      = 1.05;
        p.items[VPAD_CTL_A].nx      = 0.865; p.items[VPAD_CTL_A].ny      = 0.750; p.items[VPAD_CTL_A].scale      = 1.05;
    } else if (slotIdx == 2) {
        // Slot 3: "Minimal" — Compact & ultra-translucent for immersive Konoha exploration
        p.masterOpacity = 0.44;
        p.items[VPAD_CTL_LSTICK].nx = 0.115; p.items[VPAD_CTL_LSTICK].ny = 0.740; p.items[VPAD_CTL_LSTICK].scale = 0.92;
        p.items[VPAD_CTL_DPAD].nx   = 0.250; p.items[VPAD_CTL_DPAD].ny   = 0.800; p.items[VPAD_CTL_DPAD].scale   = 0.88;
        p.items[VPAD_CTL_LB].nx     = 0.070; p.items[VPAD_CTL_LB].ny     = 0.300; p.items[VPAD_CTL_LB].scale     = 0.88;
        p.items[VPAD_CTL_LT].nx     = 0.085; p.items[VPAD_CTL_LT].ny     = 0.440; p.items[VPAD_CTL_LT].scale     = 0.92;
        p.items[VPAD_CTL_LT].toggleMode = true;
        p.items[VPAD_CTL_RSTICK].nx = 0.710; p.items[VPAD_CTL_RSTICK].ny = 0.800; p.items[VPAD_CTL_RSTICK].scale = 0.90;
        p.items[VPAD_CTL_Y].nx      = 0.875; p.items[VPAD_CTL_Y].ny      = 0.485; p.items[VPAD_CTL_Y].scale      = 0.92;
        p.items[VPAD_CTL_X].nx      = 0.806; p.items[VPAD_CTL_X].ny      = 0.615; p.items[VPAD_CTL_X].scale      = 0.92;
        p.items[VPAD_CTL_B].nx      = 0.942; p.items[VPAD_CTL_B].ny      = 0.615; p.items[VPAD_CTL_B].scale      = 0.92;
        p.items[VPAD_CTL_A].nx      = 0.875; p.items[VPAD_CTL_A].ny      = 0.745; p.items[VPAD_CTL_A].scale      = 0.92;
        p.items[VPAD_CTL_RT].nx     = 0.805; p.items[VPAD_CTL_RT].ny     = 0.350; p.items[VPAD_CTL_RT].scale     = 0.92;
        p.items[VPAD_CTL_RB].nx     = 0.925; p.items[VPAD_CTL_RB].ny     = 0.310; p.items[VPAD_CTL_RB].scale     = 0.88;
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
        case VPAD_ACT_GP_BACK:       return @"BACK";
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
        case 0: return [UIColor colorWithRed:1.00 green:0.54 blue:0.14 alpha:alpha]; // shinobi orange
        case 1: return [UIColor colorWithRed:0.18 green:0.80 blue:1.00 alpha:alpha]; // chakra cyan
        case 2: return [UIColor colorWithRed:0.98 green:0.28 blue:0.34 alpha:alpha]; // sharingan crimson
        case 3: return [UIColor colorWithRed:0.22 green:0.88 blue:0.50 alpha:alpha]; // leaf emerald
        case 4: return [UIColor colorWithRed:1.00 green:0.82 blue:0.22 alpha:alpha]; // kunai gold
        default:return [UIColor colorWithRed:0.74 green:0.78 blue:0.86 alpha:alpha]; // clean silver-slate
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
    return vpadState().slots[std::clamp(vpadState().activeSlot, 0, 2)];
}

static void parseProfileDictLocked(int slotIdx, NSDictionary* dict) {
    resetSlotLocked(slotIdx);
    if (![dict isKindOfClass:[NSDictionary class]]) return;
    VPadProfile& p = vpadState().slots[slotIdx];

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
        @"masterOpacity": @(p.masterOpacity),
        @"stickDeadzone": @(p.stickDeadzone),
        @"items": itemsOut
    };
}

static void saveAllLocked() {
    if (vpadState().configPath.empty()) vpadState().configPath = resolveConfigPath();
    NSDictionary* root = @{
        @"version": @(kVPadConfigVersion),
        @"activeSlot": @(vpadState().activeSlot),
        @"slots": @[
            serializeProfileLocked(vpadState().slots[0]),
            serializeProfileLocked(vpadState().slots[1]),
            serializeProfileLocked(vpadState().slots[2])
        ]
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
    vpadState().activeSlot = 0;
    for (int s = 0; s < 3; ++s) resetSlotLocked(s);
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

    // Auto-migrate older v2 layouts to the redesigned v3 Shinobi layouts
    int ver = [root[@"version"] respondsToSelector:@selector(intValue)] ? [root[@"version"] intValue] : 0;
    if (ver < kVPadConfigVersion) {
        fprintf(stderr, "[ios_vpad] Migrating vpad_profiles.json v%d -> v%d (Shinobi Touch Redesign)\n",
                ver, kVPadConfigVersion);
        saveAllLocked();
        return;
    }

    if ([root[@"activeSlot"] respondsToSelector:@selector(intValue)]) {
        vpadState().activeSlot = std::clamp([root[@"activeSlot"] intValue], 0, 2);
    }
    NSArray* slotsArr = [root[@"slots"] isKindOfClass:[NSArray class]] ? root[@"slots"] : nil;
    if (slotsArr) {
        for (int s = 0; s < 3 && s < (int)slotsArr.count; ++s) {
            parseProfileDictLocked(s, slotsArr[s]);
        }
    }
}

static CGFloat snapCoord(CGFloat v, CGFloat step, bool enabled) {
    if (!enabled || step <= 0.001) return v;
    return std::round(v / step) * step;
}

static CGFloat safeClamp(CGFloat v, CGFloat lo, CGFloat hi) {
    if (hi < lo) return (lo + hi) * 0.5;
    return std::clamp(v, lo, hi);
}

// SDL3 Virtual Joystick + Keyboard bridge
static SDL_Joystick* g_sdlVirtJoy = nullptr;
static SDL_JoystickID g_sdlJoyId = 0;
static bool g_sdlVirtReady = false;

static void ensureSDLVirtualJoystick(bool allowInitSubsys = true) {
    if (g_sdlVirtReady && g_sdlVirtJoy) return;
    if (!SDL_WasInit(SDL_INIT_JOYSTICK)) {
        if (!allowInitSubsys || !SDL_WasInit(SDL_INIT_VIDEO | SDL_INIT_EVENTS)) return;
        if (!SDL_InitSubSystem(SDL_INIT_JOYSTICK)) return;
    }
    SDL_VirtualJoystickDesc desc;
    SDL_INIT_INTERFACE(&desc);
    desc.type = SDL_JOYSTICK_TYPE_GAMEPAD;
    desc.naxes = 6;     // 0:LX, 1:LY, 2:RX, 3:RY, 4:LT, 5:RT
    desc.nbuttons = 15; // 0:A, 1:B, 2:X, 3:Y, 4:Back, 5:Guide, 6:Start, 7:L3, 8:R3, 9:LB, 10:RB, 11:Up, 12:Down, 13:Left, 14:Right
    desc.nhats = 1;
    desc.name = "NarutoRise iOS Custom Pad";
    desc.vendor_id = 0x045E;
    desc.product_id = 0x028E;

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

} // namespace

// ============================================================================
// Passthrough Container + Glassmorphic Tactile Controls
// ============================================================================

@interface NarutoPassThroughView : UIView
@property (nonatomic, copy) void (^onLayoutChanged)(void);
@end

@implementation NarutoPassThroughView {
    CGRect _lastLayoutBounds;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        _lastLayoutBounds = CGRectZero;
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (!CGRectEqualToRect(_lastLayoutBounds, self.bounds)) {
        _lastLayoutBounds = self.bounds;
        if (self.onLayoutChanged) self.onLayoutChanged();
    }
}
- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    if (self.onLayoutChanged) self.onLayoutChanged();
}
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    UIView* hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
}
@end

@interface NarutoCustomButton : UIButton <UIGestureRecognizerDelegate>
@property (nonatomic, assign) int controlId;
@property (nonatomic, strong) UIImpactFeedbackGenerator* haptics;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing;
- (void)pressDownFromSlide;
- (void)releaseUpFromSlide;
- (void)forceRelease;
@end

@implementation NarutoCustomButton {
    CGPoint _panStartCenter;
    UITouch* _activeTouch;
    __weak NarutoCustomButton* _slideActiveTarget;
    BOOL _latchedOn;
    BOOL _physicallyHeld;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectMake(0, 0, 52, 52)];
    if (self) {
        _controlId = ctlId;
        _latchedOn = NO;
        _physicallyHeld = NO;
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.clipsToBounds = NO;

        CGFloat fsize = isFaceButtonId(ctlId) ? 16.0 : ((ctlId == VPAD_CTL_START || ctlId == VPAD_CTL_BACK) ? 9.5 : 11.5);
        self.titleLabel.font = [UIFont systemFontOfSize:fsize weight:UIFontWeightBold];
        self.titleLabel.adjustsFontSizeToFitWidth = YES;
        self.titleLabel.minimumScaleFactor = 0.65;
        self.titleLabel.layer.shadowColor = [UIColor blackColor].CGColor;
        self.titleLabel.layer.shadowOffset = CGSizeMake(0, 1);
        self.titleLabel.layer.shadowRadius = 2.0;
        self.titleLabel.layer.shadowOpacity = 0.85;

        if (@available(iOS 10.0, *)) {
            UIImpactFeedbackStyle style = (ctlId == VPAD_CTL_LT || ctlId == VPAD_CTL_RT)
                ? UIImpactFeedbackStyleMedium : UIImpactFeedbackStyleLight;
            _haptics = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
            [_haptics prepare];
        }

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        pan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pan];
    }
    return self;
}

// Generous invisible touch cushion (+6pt on face/trigger buttons) so fast thumb taps never miss
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        return CGRectContainsPoint(self.bounds, point);
    }
    CGFloat pad = (isFaceButtonId(_controlId) || _controlId == VPAD_CTL_LT || _controlId == VPAD_CTL_RT) ? -6.0 : -4.0;
    return CGRectContainsPoint(CGRectInset(self.bounds, pad, pad), point);
}

- (VPadItemConfig)currentCfgCopy {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().items[_controlId];
}

- (BOOL)isEditing {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().editMode;
}

- (BOOL)hapticsEnabled {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().hapticsEnabled;
}

- (NSString*)displayTitleFor:(const VPadItemConfig&)cfg {
    NSString* base = actionLabel(cfg.action);
    if (cfg.action == VPAD_ACT_GP_LT) {
        if (cfg.toggleMode) return _latchedOn ? @"JUTSU ●" : @"LT·JUTSU";
        return @"LT·JUTSU";
    }
    if (cfg.action == VPAD_ACT_GP_RT) {
        return @"RT·BLK";
    }
    if (cfg.toggleMode) {
        return [base stringByAppendingString:(_latchedOn ? @" ●" : @" [T]")];
    }
    return base;
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.25 : cfg.itemAlpha;

    CGFloat minDim = std::min(self.bounds.size.width, self.bounds.size.height);
    CGFloat radius = (cfg.shape == 0) ? (minDim * 0.5) : 10.0;
    self.layer.cornerRadius = radius;
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:radius].CGPath;

    [self setTitle:[self displayTitleFor:cfg] forState:UIControlStateNormal];

    BOOL activeHighlight = _physicallyHeld || _latchedOn;
    UIColor* accent = hueColor(cfg.accentHue, 1.0);

    // Smoked-glass core + colored neon rim (brightens cleanly when pressed or latched)
    if (activeHighlight) {
        self.backgroundColor = [accent colorWithAlphaComponent:0.62];
        [self setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.layer.shadowColor = accent.CGColor;
        self.layer.shadowOffset = CGSizeZero;
        self.layer.shadowRadius = _latchedOn ? 10.0 : 7.0;
        self.layer.shadowOpacity = 0.85;
    } else {
        BOOL isSubtle = (_controlId == VPAD_CTL_START || _controlId == VPAD_CTL_BACK ||
                         _controlId == VPAD_CTL_LB || _controlId == VPAD_CTL_RB);
        self.backgroundColor = [UIColor colorWithWhite:0.06 alpha:(isSubtle ? 0.50 : 0.58)];
        [self setTitleColor:(isFaceButtonId(_controlId) ? [UIColor colorWithWhite:0.98 alpha:0.96] : [accent colorWithAlphaComponent:0.95])
                   forState:UIControlStateNormal];
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOffset = CGSizeMake(0, 1);
        self.layer.shadowRadius = 3.0;
        self.layer.shadowOpacity = 0.40;
    }

    if (editing && sel) {
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.5;
    } else if (cfg.locked && editing) {
        self.layer.borderColor = [UIColor colorWithRed:1.0 green:0.28 blue:0.28 alpha:0.92].CGColor;
        self.layer.borderWidth = 2.0;
    } else if (activeHighlight) {
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.0;
    } else {
        self.layer.borderColor = [accent colorWithAlphaComponent:(isFaceButtonId(_controlId) ? 0.80 : 0.60)].CGColor;
        self.layer.borderWidth = isFaceButtonId(_controlId) ? 1.8 : 1.4;
    }

    CGAffineTransform targetTransform = (_physicallyHeld && !editing)
        ? CGAffineTransformMakeScale(0.90, 0.90)
        : CGAffineTransformIdentity;
    if (!CGAffineTransformEqualToTransform(self.transform, targetTransform)) {
        self.transform = targetTransform;
    }
}

- (void)forceRelease {
    if (_slideActiveTarget && _slideActiveTarget != self) {
        [_slideActiveTarget releaseUpFromSlide];
    }
    _slideActiveTarget = nil;
    _activeTouch = nil;
    _physicallyHeld = NO;
    _latchedOn = NO;
    self.transform = CGAffineTransformIdentity;
    VPadItemConfig cfg = [self currentCfgCopy];
    vpadApplyAction(cfg.action, false);
    [self applyVisualConfig:cfg selected:NO editing:[self isEditing]];
}

- (void)pressDownFromSlide {
    VPadItemConfig cfg = [self currentCfgCopy];
    if (cfg.toggleMode) return;
    if (_physicallyHeld) return;
    if ([self hapticsEnabled] && _haptics) { [_haptics impactOccurred]; [_haptics prepare]; }
    _physicallyHeld = YES;
    vpadApplyAction(cfg.action, true);
    [self applyVisualConfig:cfg selected:NO editing:NO];
}

- (void)releaseUpFromSlide {
    if (!_physicallyHeld) return;
    VPadItemConfig cfg = [self currentCfgCopy];
    _physicallyHeld = NO;
    if (!cfg.toggleMode) {
        vpadApplyAction(cfg.action, false);
    }
    [self applyVisualConfig:cfg selected:NO editing:NO];
}

- (void)pressDown {
    VPadItemConfig cfg = [self currentCfgCopy];
    if ([self hapticsEnabled] && _haptics) {
        [_haptics impactOccurred];
        [_haptics prepare];
    }
    _physicallyHeld = YES;
    if (cfg.toggleMode) {
        _latchedOn = !_latchedOn;
        vpadApplyAction(cfg.action, _latchedOn ? true : false);
    } else {
        vpadApplyAction(cfg.action, true);
    }
    [self applyVisualConfig:cfg selected:NO editing:NO];
}

- (void)releaseUp {
    VPadItemConfig cfg = [self currentCfgCopy];
    _physicallyHeld = NO;
    if (!cfg.toggleMode) {
        vpadApplyAction(cfg.action, false);
    }
    [self applyVisualConfig:cfg selected:NO editing:NO];
}

- (NarutoCustomButton*)findFaceButtonAtSuperviewPoint:(CGPoint)pt {
    UIView* sup = self.superview;
    if (!sup) return nil;
    for (UIView* sub in [sup.subviews reverseObjectEnumerator]) {
        if (sub.hidden || ![sub isKindOfClass:[NarutoCustomButton class]]) continue;
        NarutoCustomButton* btn = (NarutoCustomButton*)sub;
        if (!isFaceButtonId(btn.controlId)) continue;
        if (btn != self && btn->_activeTouch != nil) continue;
        CGFloat hw = btn.bounds.size.width * 0.5 + 4.0;
        CGFloat hh = btn.bounds.size.height * 0.5 + 4.0;
        CGRect hitFrame = CGRectMake(btn.center.x - hw, btn.center.y - hh, hw * 2.0, hh * 2.0);
        if (CGRectContainsPoint(hitFrame, pt)) {
            return btn;
        }
    }
    return nil;
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
        return;
    }
    UITouch* t = [touches anyObject];
    if (!t || _activeTouch) return;
    _activeTouch = t;
    _slideActiveTarget = self;
    [self pressDown];
}

// Smooth thumb-roll combo sliding across A / B / X / Y in gameplay mode
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing] || !_activeTouch || !isFaceButtonId(_controlId)) return;
    if (![touches containsObject:_activeTouch]) return;
    VPadItemConfig selfCfg = [self currentCfgCopy];
    if (selfCfg.toggleMode || !self.superview) return;

    CGPoint supPt = [_activeTouch locationInView:self.superview];
    NarutoCustomButton* hovered = [self findFaceButtonAtSuperviewPoint:supPt];
    if (hovered && hovered != _slideActiveTarget) {
        NarutoCustomButton* prev = _slideActiveTarget;
        if (prev) [prev releaseUpFromSlide];
        _slideActiveTarget = hovered;
        [hovered pressDownFromSlide];
    }
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) {
        _activeTouch = nil;
        NarutoCustomButton* cur = _slideActiveTarget;
        _slideActiveTarget = nil;
        if (cur && cur != self) {
            [cur releaseUpFromSlide];
            if (_physicallyHeld) [self releaseUp];
        } else {
            [self releaseUp];
        }
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) {
        _activeTouch = nil;
        NarutoCustomButton* cur = _slideActiveTarget;
        _slideActiveTarget = nil;
        if (cur && cur != self) [cur releaseUpFromSlide];
        [self releaseUp];
    }
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)gestureRecognizer {
    (void)gestureRecognizer;
    return [self isEditing];
}

- (void)handlePan:(UIPanGestureRecognizer*)pan {
    if (![self isEditing]) return;
    VPadItemConfig cfg = [self currentCfgCopy];
    if (cfg.locked) return;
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
    target.x = safeClamp(target.x, hw + 4, sup.bounds.size.width - hw - 4);
    target.y = safeClamp(target.y, hh + 4, sup.bounds.size.height - hh - 4);
    self.center = target;
    if (self.onMovedForEdit) {
        self.onMovedForEdit(_controlId, target);
    }
}

@end

@interface NarutoCustomStick : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, assign) int controlId;
@property (nonatomic, assign) int axisX;
@property (nonatomic, assign) int axisY;
@property (nonatomic, assign) int clickButton;
@property (nonatomic, assign) BOOL isLeftStick;
@property (nonatomic, strong) UIImpactFeedbackGenerator* haptics;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing;
- (void)resetStick;
@end

@implementation NarutoCustomStick {
    UIView* _knobView;
    UIView* _innerDot;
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
    self = [super initWithFrame:CGRectMake(0, 0, 122, 122)];
    if (self) {
        _controlId = ctlId;
        _axisX = axX;
        _axisY = axY;
        _clickButton = btn;
        _isLeftStick = isLeft;
        _maxRadius = 42.0;
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.clipsToBounds = NO;
        self.layer.borderWidth = 1.5;

        _innerDot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 6, 6)];
        _innerDot.layer.cornerRadius = 3.0;
        _innerDot.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.25];
        _innerDot.userInteractionEnabled = NO;
        [self addSubview:_innerDot];

        _knobView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 46, 46)];
        _knobView.center = CGPointMake(61, 61);
        _knobView.layer.borderWidth = 1.8;
        _knobView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.85].CGColor;
        _knobView.userInteractionEnabled = NO;
        [self addSubview:_knobView];

        if (@available(iOS 10.0, *)) {
            _haptics = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_haptics prepare];
        }

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        pan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pan];
    }
    return self;
}

// Forgiving capture zone: static sticks stay anchored with +14pt cushion;
// dynamic sticks float smoothly within their half of the screen
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        return CGRectContainsPoint(self.bounds, point);
    }
    if ([self isDynamicStick]) {
        CGRect expanded = _isLeftStick
            ? CGRectMake(self.bounds.origin.x - 32.0,
                         self.bounds.origin.y - 16.0,
                         self.bounds.size.width + 44.0,
                         self.bounds.size.height + 44.0)
            : CGRectMake(self.bounds.origin.x - 16.0,
                         self.bounds.origin.y - 16.0,
                         self.bounds.size.width + 32.0,
                         self.bounds.size.height + 36.0);
        return CGRectContainsPoint(expanded, point);
    }
    return CGRectContainsPoint(CGRectInset(self.bounds, -14.0, -14.0), point);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat s = std::min(self.bounds.size.width, self.bounds.size.height);
    _maxRadius = s * 0.36;
    CGFloat ks = s * 0.38;
    _innerDot.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    _knobView.bounds = CGRectMake(0, 0, ks, ks);
    _knobView.layer.cornerRadius = ks * 0.5;
    _knobView.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:_knobView.bounds].CGPath;
    if (!_activeTouch) {
        _knobView.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    }
}

- (VPadItemConfig)currentCfgCopy {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().items[_controlId];
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.25 : cfg.itemAlpha;
    CGFloat s = std::min(self.bounds.size.width, self.bounds.size.height);
    self.layer.cornerRadius = (cfg.shape == 0) ? (s * 0.5) : 18.0;

    UIColor* accent = hueColor(cfg.accentHue, 1.0);
    self.backgroundColor = [UIColor colorWithWhite:0.05 alpha:(_activeTouch ? 0.38 : 0.26)];
    _knobView.backgroundColor = _activeTouch
        ? [accent colorWithAlphaComponent:0.75]
        : [UIColor colorWithWhite:0.14 alpha:0.74];
    _knobView.layer.borderColor = _activeTouch
        ? [UIColor whiteColor].CGColor
        : [accent colorWithAlphaComponent:0.88].CGColor;
    _knobView.layer.shadowColor = _activeTouch ? accent.CGColor : [UIColor blackColor].CGColor;
    _knobView.layer.shadowOffset = CGSizeZero;
    _knobView.layer.shadowRadius = _activeTouch ? 8.0 : 3.0;
    _knobView.layer.shadowOpacity = _activeTouch ? 0.80 : 0.45;

    if (editing && sel) {
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.5;
    } else {
        self.layer.borderColor = [accent colorWithAlphaComponent:(_activeTouch ? 0.75 : 0.42)].CGColor;
        self.layer.borderWidth = 1.4;
    }
}

- (BOOL)isEditing {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().editMode;
}

- (BOOL)isDynamicStick {
    VPadLockGuard lock(g_vpadMtx);
    const VPadProfile& p = activeProfileLocked();
    return _isLeftStick ? p.dynamicLeftStick : p.dynamicRightStick;
}

- (BOOL)shouldAutoCenter {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().autoCenterStick;
}

- (BOOL)hapticsEnabled {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().hapticsEnabled;
}

- (float)deadzone {
    VPadLockGuard lock(g_vpadMtx);
    return (float)activeProfileLocked().stickDeadzone;
}

// Smooth radial deadzone + rescaling for precision walking & crisp Jutsu hand seals
- (void)updateStickFromPoint:(CGPoint)pt {
    CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGFloat dx = pt.x - c.x;
    CGFloat dy = pt.y - c.y;
    CGFloat dist = std::hypot(dx, dy);
    if (dist > _maxRadius && dist > 0.0001) {
        dx = dx * (_maxRadius / dist);
        dy = dy * (_maxRadius / dist);
        dist = _maxRadius;
    }
    _knobView.center = CGPointMake(c.x + dx, c.y + dy);

    float dz = [self deadzone];
    float mag = (float)(dist / std::max((CGFloat)1.0, _maxRadius));
    float outX = 0.0f;
    float outY = 0.0f;
    if (mag > dz && mag > 0.0001f) {
        float scaled = std::clamp((mag - dz) / std::max(0.05f, 1.0f - dz), 0.0f, 1.0f);
        // Slight progressive curve for accurate walking & smooth camera rotation
        float curved = std::pow(scaled, 1.15f);
        outX = (float)(dx / dist) * curved;
        outY = (float)(dy / dist) * curved;
    }
    vpadSetAxis(_axisX, outX);
    vpadSetAxis(_axisY, outY);
}

- (void)resetStick {
    _activeTouch = nil;
    if ([self shouldAutoCenter]) {
        _knobView.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
        vpadSetAxis(_axisX, 0.0f);
        vpadSetAxis(_axisY, 0.0f);
    }
    if (_clickButton >= 0) {
        vpadSetButton(_clickButton, false);
    }
    VPadItemConfig cfg = [self currentCfgCopy];
    [self applyVisualConfig:cfg selected:NO editing:[self isEditing]];
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
        return;
    }
    UITouch* t = [touches anyObject];
    if (!t || _activeTouch) return;

    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - _lastTapTime < 0.26 && _clickButton >= 0) {
        vpadSetButton(_clickButton, true);
        if ([self hapticsEnabled] && _haptics) { [_haptics impactOccurred]; [_haptics prepare]; }
    }
    _lastTapTime = now;

    _activeTouch = t;
    _originCenter = self.center;
    CGPoint loc = [t locationInView:self];
    if ([self isDynamicStick] && self.superview) {
        CGPoint supLoc = [t locationInView:self.superview];
        CGFloat hw = self.bounds.size.width * 0.5;
        CGFloat hh = self.bounds.size.height * 0.5;
        CGFloat sw = self.superview.bounds.size.width;
        CGFloat sh = self.superview.bounds.size.height;
        if (_isLeftStick) {
            supLoc.x = safeClamp(supLoc.x, hw + 4, sw * 0.42);
        } else {
            supLoc.x = safeClamp(supLoc.x, sw * 0.52, sw - hw - 4);
        }
        supLoc.y = safeClamp(supLoc.y, sh * 0.38, sh - hh - 4);
        self.center = supLoc;
        loc = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    }
    VPadItemConfig cfg = [self currentCfgCopy];
    [self applyVisualConfig:cfg selected:NO editing:NO];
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
        if ([self isDynamicStick]) self.center = _originCenter;
        [self resetStick];
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if ([self isDynamicStick]) self.center = _originCenter;
    [self resetStick];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)gestureRecognizer {
    (void)gestureRecognizer;
    return [self isEditing];
}

- (void)handlePan:(UIPanGestureRecognizer*)pan {
    if (![self isEditing]) return;
    VPadItemConfig cfg = [self currentCfgCopy];
    if (cfg.locked) return;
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
    target.x = safeClamp(target.x, hw + 4, sup.bounds.size.width - hw - 4);
    target.y = safeClamp(target.y, hh + 4, sup.bounds.size.height - hh - 4);
    self.center = target;
    _originCenter = target;
    if (self.onMovedForEdit) {
        self.onMovedForEdit(_controlId, target);
    }
}

@end

// Crisp Cross-Shaped Glassmorphic D-Pad (no boxy dark square!)
@interface NarutoCustomDpad : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, assign) int controlId;
@property (nonatomic, strong) UIImpactFeedbackGenerator* haptics;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing;
- (void)resetHat;
@end

@implementation NarutoCustomDpad {
    CAShapeLayer* _crossLayer;
    UIView* _dirDots[4]; // 0:U, 1:D, 2:L, 3:R
    UITouch* _activeTouch;
    CGPoint _panStartCenter;
    Uint8 _currentHat;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectMake(0, 0, 84, 84)];
    if (self) {
        _controlId = ctlId;
        _currentHat = SDL_HAT_CENTERED;
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.backgroundColor = [UIColor clearColor];

        _crossLayer = [CAShapeLayer layer];
        _crossLayer.lineWidth = 1.4;
        _crossLayer.lineJoin = kCALineJoinRound;
        [self.layer addSublayer:_crossLayer];

        const char* arrows[4] = {"▲", "▼", "◄", "►"};
        for (int i = 0; i < 4; ++i) {
            UILabel* l = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 22, 22)];
            l.textAlignment = NSTextAlignmentCenter;
            l.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightBold];
            l.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
            l.text = @(arrows[i]);
            l.userInteractionEnabled = NO;
            [self addSubview:l];
            _dirDots[i] = l;
        }

        if (@available(iOS 10.0, *)) {
            _haptics = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_haptics prepare];
        }

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        pan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    if ([self isEditing]) return CGRectContainsPoint(self.bounds, point);
    return CGRectContainsPoint(CGRectInset(self.bounds, -6.0, -6.0), point);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat arm = std::min(w, h) * 0.34;
    CGFloat cx = w * 0.5;
    CGFloat cy = h * 0.5;
    CGFloat halfA = arm * 0.5;

    // Clean rounded '+' cross path
    UIBezierPath* p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(cx - halfA, 2.0)];
    [p addLineToPoint:CGPointMake(cx + halfA, 2.0)];
    [p addLineToPoint:CGPointMake(cx + halfA, cy - halfA)];
    [p addLineToPoint:CGPointMake(w - 2.0, cy - halfA)];
    [p addLineToPoint:CGPointMake(w - 2.0, cy + halfA)];
    [p addLineToPoint:CGPointMake(cx + halfA, cy + halfA)];
    [p addLineToPoint:CGPointMake(cx + halfA, h - 2.0)];
    [p addLineToPoint:CGPointMake(cx - halfA, h - 2.0)];
    [p addLineToPoint:CGPointMake(cx - halfA, cy + halfA)];
    [p addLineToPoint:CGPointMake(2.0, cy + halfA)];
    [p addLineToPoint:CGPointMake(2.0, cy - halfA)];
    [p addLineToPoint:CGPointMake(cx - halfA, cy - halfA)];
    [p closePath];
    _crossLayer.frame = self.bounds;
    _crossLayer.path = p.CGPath;

    CGFloat off = std::min(w, h) * 0.33;
    _dirDots[0].center = CGPointMake(cx, cy - off);
    _dirDots[1].center = CGPointMake(cx, cy + off);
    _dirDots[2].center = CGPointMake(cx - off, cy);
    _dirDots[3].center = CGPointMake(cx + off, cy);
}

- (VPadItemConfig)currentCfgCopy {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().items[_controlId];
}

- (BOOL)hapticsEnabled {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().hapticsEnabled;
}

- (void)updateDirectionVisuals {
    UIColor* activeCol = hueColor(0, 1.0); // shinobi orange highlight on pressed arrow
    UIColor* idleCol = [UIColor colorWithWhite:1.0 alpha:0.55];
    BOOL flags[4] = {
        (_currentHat & SDL_HAT_UP) != 0,
        (_currentHat & SDL_HAT_DOWN) != 0,
        (_currentHat & SDL_HAT_LEFT) != 0,
        (_currentHat & SDL_HAT_RIGHT) != 0
    };
    for (int i = 0; i < 4; ++i) {
        UILabel* l = (UILabel*)_dirDots[i];
        l.textColor = flags[i] ? activeCol : idleCol;
        l.transform = flags[i] ? CGAffineTransformMakeScale(1.35, 1.35) : CGAffineTransformIdentity;
    }
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.25 : cfg.itemAlpha;
    UIColor* accent = hueColor(cfg.accentHue, 1.0);
    _crossLayer.fillColor = [UIColor colorWithWhite:0.06 alpha:0.54].CGColor;
    if (editing && sel) {
        _crossLayer.strokeColor = [UIColor whiteColor].CGColor;
        _crossLayer.lineWidth = 2.4;
    } else {
        _crossLayer.strokeColor = [accent colorWithAlphaComponent:0.52].CGColor;
        _crossLayer.lineWidth = 1.4;
    }
    [self updateDirectionVisuals];
}

- (BOOL)isEditing {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().editMode;
}

- (void)updateHatFromPoint:(CGPoint)pt {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat dx = (pt.x - w * 0.5) / std::max((CGFloat)1.0, w * 0.5);
    CGFloat dy = (pt.y - h * 0.5) / std::max((CGFloat)1.0, h * 0.5);
    Uint8 hat = SDL_HAT_CENTERED;
    if (std::hypot(dx, dy) >= 0.20) {
        if (dy < -0.35) hat |= SDL_HAT_UP;
        if (dy >  0.35) hat |= SDL_HAT_DOWN;
        if (dx < -0.35) hat |= SDL_HAT_LEFT;
        if (dx >  0.35) hat |= SDL_HAT_RIGHT;
    }
    if (hat != _currentHat) {
        _currentHat = hat;
        if (hat != SDL_HAT_CENTERED && [self hapticsEnabled] && _haptics) {
            [_haptics impactOccurred];
            [_haptics prepare];
        }
        vpadSetHat(hat);
        vpadSetButton(11, (hat & SDL_HAT_UP) != 0);
        vpadSetButton(12, (hat & SDL_HAT_DOWN) != 0);
        vpadSetButton(13, (hat & SDL_HAT_LEFT) != 0);
        vpadSetButton(14, (hat & SDL_HAT_RIGHT) != 0);
        [self updateDirectionVisuals];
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
    [self updateDirectionVisuals];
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
    if (!_activeTouch || [touches containsObject:_activeTouch]) [self resetHat];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    [self resetHat];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer*)gestureRecognizer {
    (void)gestureRecognizer;
    return [self isEditing];
}

- (void)handlePan:(UIPanGestureRecognizer*)pan {
    if (![self isEditing]) return;
    VPadItemConfig cfg = [self currentCfgCopy];
    if (cfg.locked) return;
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
    target.x = safeClamp(target.x, hw + 4, sup.bounds.size.width - hw - 4);
    target.y = safeClamp(target.y, hh + 4, sup.bounds.size.height - hh - 4);
    self.center = target;
    if (self.onMovedForEdit) self.onMovedForEdit(_controlId, target);
}

@end

// ============================================================================
// Studio Customizer + Quick Top-Right Switcher (Preset / Pad / Edit)
// ============================================================================

@interface NarutoVPadStudioController : NSObject
@property (nonatomic, strong) UIView* containerView;
@property (nonatomic, strong) UIView* controlsLayer;
@property (nonatomic, strong) UIView* studioPanel;
@property (nonatomic, strong) UIButton* quickPresetBtn;
@property (nonatomic, strong) UIButton* toggleBtn;
@property (nonatomic, strong) UIButton* studioBtn;
@property (nonatomic, assign) int selectedCtl;

// Studio controls
@property (nonatomic, strong) UIButton* slotBtn;
@property (nonatomic, strong) UIButton* ctlPickerBtn;
@property (nonatomic, strong) UIButton* bindBtn;
@property (nonatomic, strong) UIButton* shapeBtn;
@property (nonatomic, strong) UIButton* colorBtn;
@property (nonatomic, strong) UIButton* toggleModeBtn;
@property (nonatomic, strong) UIButton* hideCtlBtn;
@property (nonatomic, strong) UIButton* lockCtlBtn;
@property (nonatomic, strong) UIButton* snapBtn;
@property (nonatomic, strong) UIButton* dynStickBtn;
@property (nonatomic, strong) UIButton* hapticBtn;
@property (nonatomic, strong) UISlider* scaleSlider;
@property (nonatomic, strong) UISlider* itemAlphaSlider;
@property (nonatomic, strong) UISlider* masterAlphaSlider;
@property (nonatomic, strong) UISlider* deadzoneSlider;
@property (nonatomic, strong) UILabel* infoLbl;

+ (instancetype)shared;
- (void)installIfNeeded;
- (void)refreshAll;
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
        _selectedCtl = VPAD_CTL_LT;
        {
            VPadLockGuard lock(g_vpadMtx);
            loadAllLocked();
        }
        [self buildUI];
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(onPhysicalControllerChanged:)
                   name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(onPhysicalControllerChanged:)
                   name:GCControllerDidDisconnectNotification object:nil];
        [nc addObserver:self selector:@selector(onAppResignOrBackground:)
                   name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onAppResignOrBackground:)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
    }
    return self;
}

- (void)onPhysicalControllerChanged:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self releaseAllControls];
        [self refreshAll];
    });
}

- (void)onAppResignOrBackground:(NSNotification*)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self releaseAllControls];
    });
}

- (UIButton*)makePill:(NSString*)title frame:(CGRect)r color:(UIColor*)col action:(SEL)sel compact:(BOOL)compact {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = r;
    b.backgroundColor = [UIColor colorWithWhite:0.08 alpha:(compact ? 0.62 : 0.90)];
    b.layer.cornerRadius = compact ? (r.size.height * 0.5) : 7.0;
    b.layer.borderWidth = 1.0;
    b.layer.borderColor = [col colorWithAlphaComponent:(compact ? 0.35 : 0.55)].CGColor;
    [b setTitleColor:col forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:(compact ? 9.5 : 10.5) weight:UIFontWeightBold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.7;
    [b setTitle:title forState:UIControlStateNormal];
    if (sel) [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildUI {
    NarutoPassThroughView* rootContainer = [[NarutoPassThroughView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    rootContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    rootContainer.backgroundColor = [UIColor clearColor];
    rootContainer.layer.zPosition = 5000.0; // Above game CAMetalLayer, cleanly below ios_perf_hud (9999)
    __weak typeof(self) weakLayoutSelf = self;
    rootContainer.onLayoutChanged = ^{
        __strong typeof(self) s = weakLayoutSelf;
        if (s) [s refreshAll];
    };
    self.containerView = rootContainer;

    self.controlsLayer = [[NarutoPassThroughView alloc] initWithFrame:self.containerView.bounds];
    self.controlsLayer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.controlsLayer.backgroundColor = [UIColor clearColor];
    [self.containerView addSubview:self.controlsLayer];

    __weak typeof(self) weakSelf = self;
    void (^selectCb)(int) = ^(int ctl) {
        __strong typeof(self) s = weakSelf;
        if (!s) return;
        s.selectedCtl = ctl;
        [s syncControlsToSelected];
        [s refreshAll];
    };
    void (^moveCb)(int, CGPoint) = ^(int ctl, CGPoint pt) {
        __strong typeof(self) s = weakSelf;
        if (!s) return;
        CGFloat w = std::max((CGFloat)1.0, s.controlsLayer.bounds.size.width);
        CGFloat h = std::max((CGFloat)1.0, s.controlsLayer.bounds.size.height);
        VPadLockGuard lock(g_vpadMtx);
        VPadProfile& prof = activeProfileLocked();
        if (prof.items[ctl].locked) return;
        CGFloat nx = std::clamp(pt.x / w, (CGFloat)0.03, (CGFloat)0.97);
        CGFloat ny = std::clamp(pt.y / h, (CGFloat)0.03, (CGFloat)0.96);
        prof.items[ctl].nx = snapCoord(nx, prof.gridStep, prof.snapToGrid);
        prof.items[ctl].ny = snapCoord(ny, prof.gridStep, prof.snapToGrid);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(self) s2 = weakSelf;
            if (s2) [s2 syncControlsToSelected];
        });
    };

    NarutoCustomStick* lstick = [[NarutoCustomStick alloc] initWithControlId:VPAD_CTL_LSTICK
                                                                     axisX:0 axisY:1
                                                               clickButton:7 isLeftStick:YES];
    lstick.onSelectForEdit = selectCb;
    lstick.onMovedForEdit = moveCb;
    _views[VPAD_CTL_LSTICK] = lstick;
    _baseSizes[VPAD_CTL_LSTICK] = CGSizeMake(122, 122);
    [self.controlsLayer addSubview:lstick];

    NarutoCustomStick* rstick = [[NarutoCustomStick alloc] initWithControlId:VPAD_CTL_RSTICK
                                                                     axisX:2 axisY:3
                                                               clickButton:8 isLeftStick:NO];
    rstick.onSelectForEdit = selectCb;
    rstick.onMovedForEdit = moveCb;
    _views[VPAD_CTL_RSTICK] = rstick;
    _baseSizes[VPAD_CTL_RSTICK] = CGSizeMake(96, 96);
    [self.controlsLayer addSubview:rstick];

    NarutoCustomDpad* dpad = [[NarutoCustomDpad alloc] initWithControlId:VPAD_CTL_DPAD];
    dpad.onSelectForEdit = selectCb;
    dpad.onMovedForEdit = moveCb;
    _views[VPAD_CTL_DPAD] = dpad;
    _baseSizes[VPAD_CTL_DPAD] = CGSizeMake(84, 84);
    [self.controlsLayer addSubview:dpad];

    CGSize defBtnSizes[VPAD_CTL_COUNT];
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) defBtnSizes[i] = CGSizeMake(52, 52);
    defBtnSizes[VPAD_CTL_LB]    = CGSizeMake(54, 28);
    defBtnSizes[VPAD_CTL_RB]    = CGSizeMake(54, 28);
    defBtnSizes[VPAD_CTL_LT]    = CGSizeMake(66, 36);
    defBtnSizes[VPAD_CTL_RT]    = CGSizeMake(66, 36);
    defBtnSizes[VPAD_CTL_L3]    = CGSizeMake(40, 24);
    defBtnSizes[VPAD_CTL_R3]    = CGSizeMake(40, 24);
    defBtnSizes[VPAD_CTL_START] = CGSizeMake(48, 20);
    defBtnSizes[VPAD_CTL_BACK]  = CGSizeMake(48, 20);

    for (int i = VPAD_CTL_A; i < VPAD_CTL_COUNT; ++i) {
        NarutoCustomButton* b = [[NarutoCustomButton alloc] initWithControlId:i];
        b.onSelectForEdit = selectCb;
        b.onMovedForEdit = moveCb;
        _views[i] = b;
        _baseSizes[i] = defBtnSizes[i];
        [self.controlsLayer addSubview:b];
    }

    // Ultra-slim top-right corner triggers (stay cleanly above Sasuke's HP bar)
    self.quickPresetBtn = [self makePill:@"2T" frame:CGRectMake(0, 0, 34, 20)
                                   color:hueColor(1, 0.95) action:@selector(onQuickCyclePreset) compact:YES];
    self.toggleBtn      = [self makePill:@"PAD" frame:CGRectMake(0, 0, 40, 20)
                                   color:[UIColor colorWithWhite:0.92 alpha:0.9] action:@selector(onTogglePad) compact:YES];
    self.studioBtn      = [self makePill:@"EDIT" frame:CGRectMake(0, 0, 44, 20)
                                   color:hueColor(0, 0.95) action:@selector(onToggleStudio) compact:YES];
    [self.containerView addSubview:self.quickPresetBtn];
    [self.containerView addSubview:self.toggleBtn];
    [self.containerView addSubview:self.studioBtn];

    // Full multi-row Studio Customizer bar
    CGFloat pw = 620, ph = 112;
    self.studioPanel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, pw, ph)];
    self.studioPanel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.94];
    self.studioPanel.layer.cornerRadius = 12;
    self.studioPanel.layer.borderWidth = 1.5;
    self.studioPanel.layer.borderColor = hueColor(0, 0.9).CGColor;
    self.studioPanel.hidden = YES;

    // Row 1 (y = 8)
    self.slotBtn      = [self makePill:@"Slot 1" frame:CGRectMake(8, 8, 68, 26)
                                 color:[UIColor cyanColor] action:@selector(onCycleSlot) compact:NO];
    self.ctlPickerBtn = [self makePill:@"Ctl: LT" frame:CGRectMake(80, 8, 76, 26)
                                 color:[UIColor yellowColor] action:@selector(onCycleControl) compact:NO];
    self.bindBtn      = [self makePill:@"Bind: LT" frame:CGRectMake(160, 8, 88, 26)
                                 color:[UIColor orangeColor] action:@selector(onCycleAction) compact:NO];
    self.shapeBtn     = [self makePill:@"Shape:Rnd" frame:CGRectMake(252, 8, 82, 26)
                                 color:[UIColor whiteColor] action:@selector(onCycleShape) compact:NO];
    self.colorBtn     = [self makePill:@"Color" frame:CGRectMake(338, 8, 64, 26)
                                 color:[UIColor greenColor] action:@selector(onCycleColor) compact:NO];
    self.infoLbl = [[UILabel alloc] initWithFrame:CGRectMake(408, 8, 204, 26)];
    self.infoLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.infoLbl.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
    self.infoLbl.textAlignment = NSTextAlignmentRight;
    self.infoLbl.text = @"Drag item • Tap to edit";

    // Row 2 (y = 40)
    self.toggleModeBtn = [self makePill:@"Toggle:ON" frame:CGRectMake(8, 40, 90, 26)
                                  color:[UIColor whiteColor] action:@selector(onToggleMode) compact:NO];
    self.hideCtlBtn    = [self makePill:@"Show:YES" frame:CGRectMake(104, 40, 82, 26)
                                  color:[UIColor whiteColor] action:@selector(onToggleHideCtl) compact:NO];
    self.lockCtlBtn    = [self makePill:@"Lock:NO" frame:CGRectMake(192, 40, 82, 26)
                                  color:[UIColor whiteColor] action:@selector(onToggleLockCtl) compact:NO];
    self.snapBtn       = [self makePill:@"Grid:ON" frame:CGRectMake(280, 40, 82, 26)
                                  color:[UIColor cyanColor] action:@selector(onToggleSnap) compact:NO];
    self.dynStickBtn   = [self makePill:@"Stk:STAT" frame:CGRectMake(368, 40, 82, 26)
                                  color:[UIColor cyanColor] action:@selector(onToggleDynStick) compact:NO];
    self.hapticBtn     = [self makePill:@"Vib:ON" frame:CGRectMake(456, 40, 74, 26)
                                  color:[UIColor greenColor] action:@selector(onToggleHaptic) compact:NO];
    UIButton* resetBtn = [self makePill:@"Reset" frame:CGRectMake(536, 40, 76, 26)
                                  color:[UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:1.0]
                                 action:@selector(onResetSlot) compact:NO];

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
        self.slotBtn, self.ctlPickerBtn, self.bindBtn, self.shapeBtn, self.colorBtn, self.infoLbl,
        self.toggleModeBtn, self.hideCtlBtn, self.lockCtlBtn,
        self.snapBtn, self.dynStickBtn, self.hapticBtn, resetBtn,
        lSz, self.scaleSlider, lIA, self.itemAlphaSlider, lMA, self.masterAlphaSlider,
        lDZ, self.deadzoneSlider, saveBtn
    ]) {
        [self.studioPanel addSubview:sub];
    }

    [self.containerView addSubview:self.studioPanel];
    [self syncControlsToSelected];
    [self refreshAll];
}

- (void)releaseAllControls {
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
    int sIdx = std::clamp(vpadState().activeSlot, 0, 2);
    const VPadProfile& p = vpadState().slots[sIdx];
    int cIdx = std::clamp(self.selectedCtl, 0, (int)VPAD_CTL_COUNT - 1);
    const VPadItemConfig& ic = p.items[cIdx];

    NSString* shortTags[3] = {@"2T", @"4F", @"MIN"};
    [self.quickPresetBtn setTitle:shortTags[sIdx] forState:UIControlStateNormal];
    [self.toggleBtn setTitle:(p.enabled ? @"PAD" : @"OFF") forState:UIControlStateNormal];
    [self.slotBtn setTitle:[NSString stringWithFormat:@"Slot %d", sIdx + 1] forState:UIControlStateNormal];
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
    [self.toggleModeBtn setTitle:(ic.toggleMode ? @"Toggle:ON" : @"Toggle:OFF") forState:UIControlStateNormal];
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
    [self.hapticBtn setTitle:(p.hapticsEnabled ? @"Vib:ON" : @"Vib:OFF") forState:UIControlStateNormal];

    self.scaleSlider.value = (float)ic.scale;
    self.itemAlphaSlider.value = (float)ic.itemAlpha;
    self.masterAlphaSlider.value = (float)p.masterOpacity;
    self.deadzoneSlider.value = (float)p.stickDeadzone;

    self.infoLbl.text = [NSString stringWithFormat:@"%@ • x:%.2f y:%.2f s:%.2f",
                         @(p.name.c_str()), ic.nx, ic.ny, ic.scale];
}

- (void)onQuickCyclePreset {
    [self releaseAllControls];
    {
        VPadLockGuard lock(g_vpadMtx);
        vpadState().activeSlot = (vpadState().activeSlot + 1) % 3;
        vpadState().slots[vpadState().activeSlot].enabled = true;
        vpadState().slots[vpadState().activeSlot].editMode = false;
        saveAllLocked();
    }
    self.studioPanel.hidden = YES;
    [self.studioBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    [self syncControlsToSelected];
    [self refreshAll];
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

- (void)onCycleSlot {
    [self releaseAllControls];
    {
        VPadLockGuard lock(g_vpadMtx);
        vpadState().activeSlot = (vpadState().activeSlot + 1) % 3;
        vpadState().slots[vpadState().activeSlot].enabled = true;
        vpadState().slots[vpadState().activeSlot].editMode = true;
        saveAllLocked();
    }
    [self syncControlsToSelected];
    [self refreshAll];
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
}

- (void)onToggleDynStick {
    {
        VPadLockGuard lock(g_vpadMtx);
        VPadProfile& p = activeProfileLocked();
        if (!p.dynamicLeftStick && !p.dynamicRightStick) {
            // STAT -> L-DYN
            p.dynamicLeftStick = true;
            p.dynamicRightStick = false;
        } else if (p.dynamicLeftStick && !p.dynamicRightStick) {
            // L-DYN -> BOTH DYN
            p.dynamicLeftStick = true;
            p.dynamicRightStick = true;
        } else {
            // BOTH DYN (or R-DYN) -> STAT
            p.dynamicLeftStick = false;
            p.dynamicRightStick = false;
        }
    }
    [self syncControlsToSelected];
}

- (void)onToggleHaptic {
    {
        VPadLockGuard lock(g_vpadMtx);
        activeProfileLocked().hapticsEnabled = !activeProfileLocked().hapticsEnabled;
    }
    [self syncControlsToSelected];
}

- (void)onResetSlot {
    [self releaseAllControls];
    {
        VPadLockGuard lock(g_vpadMtx);
        int s = vpadState().activeSlot;
        resetSlotLocked(s);
        vpadState().slots[s].editMode = true;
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

    self.studioBtn.center      = CGPointMake(rightX - 22.0, topY + 10.0);
    self.toggleBtn.center      = CGPointMake(rightX - 68.0, topY + 10.0);
    self.quickPresetBtn.center = CGPointMake(rightX - 110.0, topY + 10.0);

    CGFloat panelScale = (w < 636.0) ? std::max((CGFloat)0.55, (w - 16.0) / 620.0) : 1.0;
    self.studioPanel.transform = CGAffineTransformMakeScale(panelScale, panelScale);
    self.studioPanel.center = CGPointMake(w * 0.5, topY + 66.0 * panelScale);

    bool enabled = true;
    bool editing = false;
    CGFloat masterOp = 0.62;
    VPadItemConfig snapCfg[VPAD_CTL_COUNT];
    {
        VPadLockGuard lock(g_vpadMtx);
        const VPadProfile& p = activeProfileLocked();
        enabled = p.enabled;
        editing = p.editMode;
        masterOp = p.masterOpacity;
        for (int i = 0; i < VPAD_CTL_COUNT; ++i) snapCfg[i] = p.items[i];
    }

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
        [targetWin addSubview:self.containerView];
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
