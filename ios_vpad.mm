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
#include <time.h>
#include <type_traits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <pthread.h>
#include <string>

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
            return 0; // circle or full capsule pill
        default:
            return 1;
    }
}

static int defaultHueFor(int idx) {
    switch (idx) {
        case VPAD_CTL_A:      return 3; // leaf emerald (Jump / Dodge)
        case VPAD_CTL_B:      return 2; // sharingan crimson (Grab / Throw)
        case VPAD_CTL_X:      return 1; // chakra cyan (Fast Attack / Combo)
        case VPAD_CTL_Y:      return 4; // kunai gold (Heavy Attack)
        case VPAD_CTL_LT:     return 1; // chakra cyan (Jutsu / Hand Seals)
        case VPAD_CTL_RT:     return 0; // shinobi orange (Block / Kawarimi)
        case VPAD_CTL_LSTICK: return 0; // naruto orange
        case VPAD_CTL_RSTICK: return 1; // chakra cyan
        default:              return 5; // clean silver-slate
    }
}

// Slot 1 (Default): "Shinobi 2T" — Ergonomic iPhone 17 layout for Naruto: Rise of a Ninja.
// - Zero overlap with top HP/Chakra portraits (y <= 0.295) or bottom FPS/Control HUD (x=0.32..0.68, y >= 0.78).
// - LT (JUTSU) sits cleanly above Left Stick with Hybrid Tap/Hold:
//   quick tap latches ON (and lights both sticks in chakra-cyan for 2-stick hand seals),
//   holding >= 240ms releases immediately when lifted.
// - RT (BLK / Kawarimi) sits inside the right thumb's upper-left golden arc next to X/Y for instant Substitution.
// - Right-half empty screen supports Touch-Swipe Camera (CamSwipe) for effortless Konoha exploration.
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
        case VPAD_CTL_LSTICK: cfg.nx = 0.116; cfg.ny = 0.710; cfg.scale = 1.00; break;
        case VPAD_CTL_DPAD:   cfg.nx = 0.252; cfg.ny = 0.818; cfg.scale = 1.00; cfg.itemAlpha = 0.78; break;
        case VPAD_CTL_LB:     cfg.nx = 0.072; cfg.ny = 0.348; cfg.scale = 1.00; cfg.itemAlpha = 0.84; break;
        case VPAD_CTL_LT:     cfg.nx = 0.104; cfg.ny = 0.468; cfg.scale = 1.00; cfg.toggleMode = true; break;
        case VPAD_CTL_RSTICK: cfg.nx = 0.716; cfg.ny = 0.812; cfg.scale = 1.00; cfg.itemAlpha = 0.86; break;
        case VPAD_CTL_Y:      cfg.nx = 0.874; cfg.ny = 0.492; cfg.scale = 1.00; break;
        case VPAD_CTL_X:      cfg.nx = 0.812; cfg.ny = 0.608; cfg.scale = 1.00; break;
        case VPAD_CTL_B:      cfg.nx = 0.936; cfg.ny = 0.608; cfg.scale = 1.00; break;
        case VPAD_CTL_A:      cfg.nx = 0.874; cfg.ny = 0.724; cfg.scale = 1.00; break;
        case VPAD_CTL_RT:     cfg.nx = 0.778; cfg.ny = 0.434; cfg.scale = 1.00; break;
        case VPAD_CTL_RB:     cfg.nx = 0.926; cfg.ny = 0.350; cfg.scale = 1.00; cfg.itemAlpha = 0.84; break;
        case VPAD_CTL_BACK:   cfg.nx = 0.388; cfg.ny = 0.044; cfg.scale = 1.00; cfg.itemAlpha = 0.76; break;
        case VPAD_CTL_START:  cfg.nx = 0.612; cfg.ny = 0.044; cfg.scale = 1.00; cfg.itemAlpha = 0.76; break;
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
    p.cameraSwipeEnabled = true;
    p.masterOpacity = 0.68;
    p.stickDeadzone = 0.07;
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        p.items[i] = defaultItemFor(i);
    }

    if (slotIdx == 1) {
        // Slot 2: "Claw 4F" — 3/4-finger claw grip: LT/RT positioned for index fingers below HP bars, instant HOLD mode
        p.masterOpacity = 0.70;
        p.items[VPAD_CTL_LSTICK].nx = 0.118; p.items[VPAD_CTL_LSTICK].ny = 0.720; p.items[VPAD_CTL_LSTICK].scale = 1.04;
        p.items[VPAD_CTL_DPAD].nx   = 0.255; p.items[VPAD_CTL_DPAD].ny   = 0.818; p.items[VPAD_CTL_DPAD].scale   = 0.95;
        p.items[VPAD_CTL_LB].nx     = 0.072; p.items[VPAD_CTL_LB].ny     = 0.342; p.items[VPAD_CTL_LB].scale     = 0.96;
        p.items[VPAD_CTL_LT].nx     = 0.184; p.items[VPAD_CTL_LT].ny     = 0.342; p.items[VPAD_CTL_LT].scale     = 1.04;
        p.items[VPAD_CTL_LT].toggleMode = false;
        p.items[VPAD_CTL_RT].nx     = 0.808; p.items[VPAD_CTL_RT].ny     = 0.342; p.items[VPAD_CTL_RT].scale     = 1.04;
        p.items[VPAD_CTL_RB].nx     = 0.924; p.items[VPAD_CTL_RB].ny     = 0.342; p.items[VPAD_CTL_RB].scale     = 0.96;
        p.items[VPAD_CTL_RSTICK].nx = 0.705; p.items[VPAD_CTL_RSTICK].ny = 0.778; p.items[VPAD_CTL_RSTICK].scale = 1.00;
        p.items[VPAD_CTL_Y].nx      = 0.866; p.items[VPAD_CTL_Y].ny      = 0.482; p.items[VPAD_CTL_Y].scale      = 1.06;
        p.items[VPAD_CTL_X].nx      = 0.790; p.items[VPAD_CTL_X].ny      = 0.614; p.items[VPAD_CTL_X].scale      = 1.06;
        p.items[VPAD_CTL_B].nx      = 0.938; p.items[VPAD_CTL_B].ny      = 0.614; p.items[VPAD_CTL_B].scale      = 1.06;
        p.items[VPAD_CTL_A].nx      = 0.866; p.items[VPAD_CTL_A].ny      = 0.750; p.items[VPAD_CTL_A].scale      = 1.06;
    } else if (slotIdx == 2) {
        // Slot 3: "Minimal" — Compact & ultra-clean for Konoha exploration & screenshots
        p.masterOpacity = 0.44;
        p.items[VPAD_CTL_LSTICK].nx = 0.110; p.items[VPAD_CTL_LSTICK].ny = 0.742; p.items[VPAD_CTL_LSTICK].scale = 0.92;
        p.items[VPAD_CTL_DPAD].nx   = 0.242; p.items[VPAD_CTL_DPAD].ny   = 0.830; p.items[VPAD_CTL_DPAD].scale   = 0.86;
        p.items[VPAD_CTL_LB].nx     = 0.068; p.items[VPAD_CTL_LB].ny     = 0.352; p.items[VPAD_CTL_LB].scale     = 0.88;
        p.items[VPAD_CTL_LT].nx     = 0.098; p.items[VPAD_CTL_LT].ny     = 0.468; p.items[VPAD_CTL_LT].scale     = 0.92;
        p.items[VPAD_CTL_LT].toggleMode = true;
        p.items[VPAD_CTL_RSTICK].nx = 0.720; p.items[VPAD_CTL_RSTICK].ny = 0.792; p.items[VPAD_CTL_RSTICK].scale = 0.90;
        p.items[VPAD_CTL_Y].nx      = 0.875; p.items[VPAD_CTL_Y].ny      = 0.490; p.items[VPAD_CTL_Y].scale      = 0.92;
        p.items[VPAD_CTL_X].nx      = 0.806; p.items[VPAD_CTL_X].ny      = 0.618; p.items[VPAD_CTL_X].scale      = 0.92;
        p.items[VPAD_CTL_B].nx      = 0.942; p.items[VPAD_CTL_B].ny      = 0.618; p.items[VPAD_CTL_B].scale      = 0.92;
        p.items[VPAD_CTL_A].nx      = 0.875; p.items[VPAD_CTL_A].ny      = 0.748; p.items[VPAD_CTL_A].scale      = 0.92;
        p.items[VPAD_CTL_RT].nx     = 0.780; p.items[VPAD_CTL_RT].ny     = 0.432; p.items[VPAD_CTL_RT].scale     = 0.92;
        p.items[VPAD_CTL_RB].nx     = 0.926; p.items[VPAD_CTL_RB].ny     = 0.352; p.items[VPAD_CTL_RB].scale     = 0.88;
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

static NSString* actionMicroHint(int act) {
    switch (act) {
        case VPAD_ACT_GP_A:  return @"JMP";
        case VPAD_ACT_GP_B:  return @"GRB";
        case VPAD_ACT_GP_X:  return @"ATK";
        case VPAD_ACT_GP_Y:  return @"HVY";
        case VPAD_ACT_GP_LT: return @"JUTSU";
        case VPAD_ACT_GP_RT: return @"BLK";
        case VPAD_ACT_GP_LB: return @"SHU";
        case VPAD_ACT_GP_RB: return @"DSH";
        default:             return nil;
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
        default:return [UIColor colorWithRed:0.78 green:0.82 blue:0.90 alpha:alpha]; // brushed silver-slate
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

    int ver = [root[@"version"] respondsToSelector:@selector(intValue)] ? [root[@"version"] intValue] : 0;
    if (ver < kVPadConfigVersion) {
        fprintf(stderr, "[ios_vpad] Migrating vpad_profiles.json v%d -> v%d (Shinobi Pro Touch v11.5)\n",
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


static std::atomic<uint32_t> g_lastRumblePacked{0};
static std::atomic<uint64_t> g_lastRumbleUpdateNs{0};

} // namespace

// ============================================================================
// In-Game Xbox 360 Rumble -> iPhone Taptic Engine (CoreHaptics) Bridge
// (Must live at global scope: Objective-C @interface/@implementation cannot be inside C++ namespace)
// ============================================================================

@interface NarutoGameRumbleBridge : NSObject {
@private
    CHHapticEngine* _engine;
    id<CHHapticAdvancedPatternPlayer> _player;
    BOOL _engineReady;
    BOOL _isPlaying;
    float _lastRaw;
    UIImpactFeedbackGenerator* _impactHeavy;
    UIImpactFeedbackGenerator* _impactLight;
}
+ (instancetype)shared;
- (void)setLowFreq:(uint16_t)low highFreq:(uint16_t)high;
- (void)stopImmediate;
- (void)markEngineReset;
@end

@implementation NarutoGameRumbleBridge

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
        _engineReady = NO;
        _isPlaying = NO;
        _lastRaw = 0.0f;
    }
    return self;
}

- (void)markEngineReset {
    _engineReady = NO;
    _isPlaying = NO;
}

- (void)ensureEngineOnMain {
    if (_engineReady && _engine && _player) return;
    if (@available(iOS 13.0, *)) {
        if (![CHHapticEngine capabilitiesForHardware].supportsHaptics) return;
        NSError* err = nil;
        if (!_engine) {
            _engine = [[CHHapticEngine alloc] initAndReturnError:&err];
            if (!_engine || err) {
                _engine = nil;
                return;
            }
            _engine.playsHapticsOnly = YES;
            _engine.autoShutdownEnabled = YES;
            __weak typeof(self) weakSelf = self;
            _engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
                (void)reason;
                __strong typeof(weakSelf) s = weakSelf;
                if (s) [s markEngineReset];
            };
            _engine.resetHandler = ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (s) [s markEngineReset];
            };
        }

        if (![_engine startAndReturnError:&err] || err) {
            _engineReady = NO;
            return;
        }

        if (!_player) {
            CHHapticEventParameter* intenParam = [[CHHapticEventParameter alloc]
                initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
            CHHapticEventParameter* sharpParam = [[CHHapticEventParameter alloc]
                initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.35f];
            CHHapticEvent* ev = [[CHHapticEvent alloc]
                initWithEventType:CHHapticEventTypeHapticContinuous
                       parameters:@[intenParam, sharpParam]
                     relativeTime:0.0
                         duration:30.0];
            CHHapticPattern* pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
            if (!pat || err) return;
            _player = [_engine createAdvancedPlayerWithPattern:pat error:&err];
            if (!_player || err) {
                _player = nil;
                return;
            }
            _player.loopEnabled = YES;
        }
        _engineReady = YES;
    }
    if (!_impactHeavy) {
        _impactHeavy = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
        [_impactHeavy prepare];
    }
    if (!_impactLight) {
        _impactLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [_impactLight prepare];
    }
}

- (void)stopImmediate {
    _lastRaw = 0.0f;
    g_lastRumblePacked.store(0, std::memory_order_relaxed);
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopImmediate];
        });
        return;
    }
    if (_player && _isPlaying) {
        [_player stopAtTime:CHHapticTimeImmediate error:nil];
    }
    _isPlaying = NO;
}

- (void)applyOnMainLow:(float)low high:(float)high {
    float raw = std::max(low, high * 0.88f);
    if (raw < 0.03f) {
        [self stopImmediate];
        return;
    }

    [self ensureEngineOnMain];

    // Crisp transient punch on sudden impact spikes (hits, slams, jutsu detonation)
    if (raw - _lastRaw > 0.32f) {
        if (low >= high && _impactHeavy) {
            [_impactHeavy impactOccurredWithIntensity:std::clamp((CGFloat)raw, (CGFloat)0.35, (CGFloat)1.0)];
            [_impactHeavy prepare];
        } else if (_impactLight) {
            [_impactLight impactOccurredWithIntensity:std::clamp((CGFloat)raw, (CGFloat)0.30, (CGFloat)1.0)];
            [_impactLight prepare];
        }
    }
    _lastRaw = raw;

    if (!_engineReady || !_player) return;

    float intensity = std::clamp(0.20f + 0.80f * std::pow(raw, 0.72f), 0.20f, 1.0f);
    float sharpness = std::clamp(0.15f + 0.75f * (high / (low + high + 0.001f)), 0.15f, 0.90f);

    CHHapticDynamicParameter* pInten = [[CHHapticDynamicParameter alloc]
        initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                      value:intensity
               relativeTime:0.0];
    CHHapticDynamicParameter* pSharp = [[CHHapticDynamicParameter alloc]
        initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl
                      value:sharpness
               relativeTime:0.0];
    NSError* err = nil;
    [_player sendParameters:@[pInten, pSharp] atTime:CHHapticTimeImmediate error:&err];
    if (err) {
        _engineReady = NO;
        _isPlaying = NO;
        return;
    }
    if (!_isPlaying) {
        [_player startAtTime:CHHapticTimeImmediate error:&err];
        if (!err) {
            _isPlaying = YES;
        } else {
            _engineReady = NO;
        }
    }
}

- (void)setLowFreq:(uint16_t)low highFreq:(uint16_t)high {
    bool allowed = true;
    {
        VPadLockGuard lock(g_vpadMtx);
        allowed = activeProfileLocked().hapticsEnabled;
    }
    if (!allowed || (low == 0 && high == 0)) {
        [self stopImmediate];
        return;
    }
    const float lf = static_cast<float>(low) / 65535.0f;
    const float hf = static_cast<float>(high) / 65535.0f;
    if ([NSThread isMainThread]) {
        [self applyOnMainLow:lf high:hf];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyOnMainLow:lf high:hf];
        });
    }
}

@end

namespace {

static void narutoVpadHandleGameRumble(Uint16 lowFreq, Uint16 highFreq) {
    const uint32_t packed = (static_cast<uint32_t>(lowFreq) << 16) | static_cast<uint32_t>(highFreq);
    const uint32_t prev = g_lastRumblePacked.load(std::memory_order_relaxed);
    if (packed == prev) return;
    const bool isEdge = (packed == 0 || prev == 0);
    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!isEdge) {
        const uint64_t prevNs = g_lastRumbleUpdateNs.load(std::memory_order_relaxed);
        const int dl = std::abs(static_cast<int>(lowFreq) - static_cast<int>(prev >> 16));
        const int dh = std::abs(static_cast<int>(highFreq) - static_cast<int>(prev & 0xFFFFu));
        if (nowNs - prevNs < 30000000ULL && dl < 8000 && dh < 8000) {
            return;
        }
    }
    g_lastRumblePacked.store(packed, std::memory_order_relaxed);
    g_lastRumbleUpdateNs.store(nowNs, std::memory_order_relaxed);
    [[NarutoGameRumbleBridge shared] setLowFreq:lowFreq highFreq:highFreq];
}

template <typename Ret>
static Ret SDLCALL vpadVirtualRumbleImpl(void* userdata, Uint16 lowFreq, Uint16 highFreq) {
    (void)userdata;
    narutoVpadHandleGameRumble(lowFreq, highFreq);
    if constexpr (std::is_same_v<Ret, bool>) {
        return true;
    } else {
        return static_cast<Ret>(0);
    }
}

template <typename FnPtr>
static void vpadBindRumbleCallback(FnPtr& slot) {
    using Ret = decltype(slot(nullptr, 0, 0));
    slot = &vpadVirtualRumbleImpl<Ret>;
}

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

// Track every logical SDL3 audio device opened by SDK/App so backgrounding silences audio immediately
static pthread_mutex_t g_sdlAudioMtx = PTHREAD_MUTEX_INITIALIZER;
static SDL_AudioDeviceID g_sdlAudioDevs[32] = {0};
static int g_sdlAudioDevCount = 0;
static bool g_sdlAudioPausedForBg = false;

static void narutoVpadPauseAllSdlAudio(bool pause) {
    SDL_AudioDeviceID snap[32];
    int n = 0;
    pthread_mutex_lock(&g_sdlAudioMtx);
    if (g_sdlAudioPausedForBg == pause) {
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
// Passthrough Container + Edit Grid + Touch-Swipe Camera Pad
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

// Soft alignment grid visible ONLY while editing in Studio mode (zero runtime overhead)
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
        self.hidden = YES;
        _gridLayer = [CAShapeLayer layer];
        _gridLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
        _gridLayer.fillColor = [UIColor clearColor].CGColor;
        _gridLayer.lineWidth = 0.75;
        [self.layer addSublayer:_gridLayer];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (!self.hidden) [self rebuildGrid];
}
- (void)rebuildGrid {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 10.0 || h < 10.0) return;
    UIBezierPath* p = [UIBezierPath bezierPath];
    for (int i = 1; i < 10; ++i) {
        CGFloat x = w * (i / 10.0);
        [p moveToPoint:CGPointMake(x, 0)];
        [p addLineToPoint:CGPointMake(x, h)];
    }
    for (int j = 1; j < 6; ++j) {
        CGFloat y = h * (j / 6.0);
        [p moveToPoint:CGPointMake(0, y)];
        [p addLineToPoint:CGPointMake(w, y)];
    }
    _gridLayer.frame = self.bounds;
    _gridLayer.path = p.CGPath;
}
@end

// Invisible Right-Half Camera Touchpad: drag anywhere on empty right screen to orbit camera in Konoha!
// Sits BELOW all buttons & sticks so controls always win hitTest first.
@interface NarutoCameraPadView : UIView
- (void)resetCameraPad;
@end

@implementation NarutoCameraPadView {
    UITouch* _activeTouch;
    CGPoint _anchorPt;
    BOOL _engaged;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = NO;
    }
    return self;
}
- (BOOL)isSwipeAllowed {
    VPadLockGuard lock(g_vpadMtx);
    const VPadProfile& p = activeProfileLocked();
    return p.enabled && !p.editMode && p.cameraSwipeEnabled;
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if (![self isSwipeAllowed]) return NO;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w <= 1.0 || h <= 1.0) return NO;
    // Strictly keep inside safe open right-center region (avoiding top HP bars & bottom FPS HUD)
    return (point.x >= w * 0.42 && point.x <= w * 0.96 &&
            point.y >= h * 0.24 && point.y <= h * 0.80);
}
- (void)resetCameraPad {
    if (_engaged) {
        vpadSetAxis(2, 0.0f);
        vpadSetAxis(3, 0.0f);
    }
    _activeTouch = nil;
    _engaged = NO;
}
- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (![self isSwipeAllowed] || _activeTouch) return;
    UITouch* t = [touches anyObject];
    if (!t) return;
    _activeTouch = t;
    _anchorPt = [t locationInView:self];
    _engaged = NO;
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (!_activeTouch || ![touches containsObject:_activeTouch]) return;
    CGPoint cur = [_activeTouch locationInView:self];
    CGFloat dx = cur.x - _anchorPt.x;
    CGFloat dy = cur.y - _anchorPt.y;
    CGFloat dist = std::hypot(dx, dy);
    if (!_engaged) {
        if (dist < 6.0) return;
        _engaged = YES;
    }
    // Smooth virtual joystick drag with gentle anchor follow so continuous 360° camera rotation feels natural
    constexpr CGFloat kCamRadius = 48.0;
    if (dist > kCamRadius * 1.35) {
        CGFloat pull = (dist - kCamRadius) / dist;
        _anchorPt.x += dx * pull;
        _anchorPt.y += dy * pull;
        dx = cur.x - _anchorPt.x;
        dy = cur.y - _anchorPt.y;
        dist = std::hypot(dx, dy);
    }
    float nx = std::clamp((float)(dx / kCamRadius), -1.0f, 1.0f);
    float ny = std::clamp((float)(dy / kCamRadius), -1.0f, 1.0f);
    vpadSetAxis(2, nx);
    vpadSetAxis(3, ny);
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if (!_activeTouch || [touches containsObject:_activeTouch]) [self resetCameraPad];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    [self resetCameraPad];
}
@end

// ============================================================================
// Sculpted Glassmorphic Button (Dual-Line Micro Labels, Hybrid Tap/Hold, Thumb-Roll)
// ============================================================================

@interface NarutoCustomButton : UIButton <UIGestureRecognizerDelegate>
@property (nonatomic, assign) int controlId;
@property (nonatomic, strong) UIImpactFeedbackGenerator* haptics;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
@property (nonatomic, copy) void (^onJutsuStateChanged)(BOOL active);
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing;
- (void)pressDownFromSlide;
- (void)releaseUpFromSlide;
- (void)forceRelease;
@end

@implementation NarutoCustomButton {
    CAGradientLayer* _glassLayer;
    CAShapeLayer* _innerRimLayer;
    CGPoint _panStartCenter;
    UITouch* _activeTouch;
    __weak NarutoCustomButton* _slideActiveTarget;
    NSTimeInterval _pressStartTime;
    BOOL _latchedOn;
    BOOL _latchedBeforePress;
    BOOL _physicallyHeld;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectMake(0, 0, 54, 54)];
    if (self) {
        _controlId = ctlId;
        _latchedOn = NO;
        _latchedBeforePress = NO;
        _physicallyHeld = NO;
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.clipsToBounds = NO;
        self.titleLabel.numberOfLines = isFaceButtonId(ctlId) ? 2 : 1;
        self.titleLabel.textAlignment = NSTextAlignmentCenter;
        self.titleLabel.adjustsFontSizeToFitWidth = YES;
        self.titleLabel.minimumScaleFactor = 0.68;

        // Static frosted top-to-bottom glass sheen (cached flat texture, zero per-frame blur!)
        _glassLayer = [CAGradientLayer layer];
        _glassLayer.startPoint = CGPointMake(0.5, 0.0);
        _glassLayer.endPoint = CGPointMake(0.5, 1.0);
        _glassLayer.masksToBounds = YES;
        [self.layer insertSublayer:_glassLayer atIndex:0];

        // Crisp 1px inner bevel ring for sculpted AAA console-pad depth
        _innerRimLayer = [CAShapeLayer layer];
        _innerRimLayer.fillColor = [UIColor clearColor].CGColor;
        _innerRimLayer.lineWidth = 1.0;
        [self.layer insertSublayer:_innerRimLayer above:_glassLayer];

        if (@available(iOS 10.0, *)) {
            UIImpactFeedbackStyle style = isTriggerButtonId(ctlId)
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

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _glassLayer.frame = self.bounds;
    _glassLayer.cornerRadius = self.layer.cornerRadius;
    CGRect insetRect = CGRectInset(self.bounds, 2.2, 2.2);
    CGFloat innerRadius = std::max((CGFloat)0.0, self.layer.cornerRadius - 2.2);
    _innerRimLayer.frame = self.bounds;
    _innerRimLayer.path = [UIBezierPath bezierPathWithRoundedRect:insetRect cornerRadius:innerRadius].CGPath;
    [CATransaction commit];
}

// Generous invisible touch cushion (+7pt on face/triggers) so rapid combat inputs never drop
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if ([self isEditing]) {
        return CGRectContainsPoint(self.bounds, point);
    }
    CGFloat pad = (isFaceButtonId(_controlId) || isTriggerButtonId(_controlId)) ? -7.0 : -5.0;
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

- (void)updateAttributedTitleFor:(const VPadItemConfig&)cfg active:(BOOL)activeHighlight accent:(UIColor*)accent {
    NSString* base = actionLabel(cfg.action);
    NSString* hint = actionMicroHint(cfg.action);

    if (isFaceButtonId(_controlId) && hint != nil && !cfg.toggleMode) {
        NSMutableParagraphStyle* ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        ps.lineSpacing = -1.5;

        UIColor* mainCol = activeHighlight ? [UIColor whiteColor] : [UIColor colorWithWhite:0.98 alpha:0.96];
        UIColor* subCol  = activeHighlight ? [UIColor colorWithWhite:1.0 alpha:0.92] : [accent colorWithAlphaComponent:0.88];

        NSMutableAttributedString* attr = [[NSMutableAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%@\n%@", base, hint]];
        NSRange rMain = NSMakeRange(0, base.length);
        NSRange rSub  = NSMakeRange(base.length + 1, hint.length);
        [attr addAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:16.5 weight:UIFontWeightHeavy],
            NSForegroundColorAttributeName: mainCol,
            NSParagraphStyleAttributeName: ps
        } range:rMain];
        [attr addAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:7.2 weight:UIFontWeightBold],
            NSForegroundColorAttributeName: subCol,
            NSParagraphStyleAttributeName: ps,
            NSKernAttributeName: @(0.6)
        } range:rSub];
        [self setAttributedTitle:attr forState:UIControlStateNormal];
        return;
    }

    NSString* label = base;
    CGFloat fsize = 11.5;
    if (cfg.action == VPAD_ACT_GP_LT) {
        label = _latchedOn ? @"JUTSU ●" : @"LT · JUTSU";
        fsize = 11.2;
    } else if (cfg.action == VPAD_ACT_GP_RT) {
        label = _physicallyHeld ? @"BLOCK ●" : @"RT · BLK";
        fsize = 11.2;
    } else if (cfg.action == VPAD_ACT_GP_LB) {
        label = @"LB · SHU";
        fsize = 9.8;
    } else if (cfg.action == VPAD_ACT_GP_RB) {
        label = @"RB · DSH";
        fsize = 9.8;
    } else if (cfg.action == VPAD_ACT_GP_START) {
        label = @"☰ START";
        fsize = 8.8;
    } else if (cfg.action == VPAD_ACT_GP_BACK) {
        label = @"⊞ MAP";
        fsize = 8.8;
    } else if (cfg.toggleMode) {
        label = [base stringByAppendingString:(_latchedOn ? @" ●" : @" [T]")];
    }

    UIColor* txtCol = activeHighlight
        ? [UIColor whiteColor]
        : (isTriggerButtonId(_controlId) ? [UIColor colorWithWhite:0.97 alpha:0.95] : [accent colorWithAlphaComponent:0.95]);
    NSAttributedString* attr = [[NSAttributedString alloc] initWithString:label attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:fsize weight:UIFontWeightBold],
        NSForegroundColorAttributeName: txtCol,
        NSKernAttributeName: @(0.35)
    }];
    [self setAttributedTitle:attr forState:UIControlStateNormal];
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.25 : cfg.itemAlpha;

    CGFloat minDim = std::min(self.bounds.size.width, self.bounds.size.height);
    CGFloat radius = (cfg.shape == 0) ? (minDim * 0.5) : 10.0;

    BOOL activeHighlight = _physicallyHeld || _latchedOn;
    UIColor* accent = hueColor(cfg.accentHue, 1.0);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.cornerRadius = radius;
    _glassLayer.cornerRadius = radius;

    if (activeHighlight) {
        _glassLayer.colors = @[
            (id)[accent colorWithAlphaComponent:0.86].CGColor,
            (id)[accent colorWithAlphaComponent:0.52].CGColor
        ];
        _innerRimLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:radius].CGPath;
        self.layer.shadowColor = accent.CGColor;
        self.layer.shadowOffset = CGSizeZero;
        self.layer.shadowRadius = _latchedOn ? 9.0 : 6.0;
        self.layer.shadowOpacity = 0.80;
    } else {
        BOOL isSubtle = (_controlId == VPAD_CTL_START || _controlId == VPAD_CTL_BACK ||
                         _controlId == VPAD_CTL_LB || _controlId == VPAD_CTL_RB);
        _glassLayer.colors = @[
            (id)[UIColor colorWithWhite:0.16 alpha:(isSubtle ? 0.56 : 0.68)].CGColor,
            (id)[UIColor colorWithWhite:0.04 alpha:(isSubtle ? 0.62 : 0.74)].CGColor
        ];
        _innerRimLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:(isFaceButtonId(_controlId) ? 0.16 : 0.11)].CGColor;
        // Zero per-frame blur shadow when idle!
        self.layer.shadowOpacity = 0.0;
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
        CGFloat rimAlpha = isFaceButtonId(_controlId) ? 0.85 : (isTriggerButtonId(_controlId) ? 0.78 : 0.50);
        self.layer.borderColor = [accent colorWithAlphaComponent:rimAlpha].CGColor;
        self.layer.borderWidth = (isFaceButtonId(_controlId) || isTriggerButtonId(_controlId)) ? 1.8 : 1.3;
    }
    [CATransaction commit];

    [self updateAttributedTitleFor:cfg active:activeHighlight accent:accent];

    CGAffineTransform targetTransform = (_physicallyHeld && !editing)
        ? CGAffineTransformMakeScale(0.91, 0.91)
        : CGAffineTransformIdentity;
    if (!CGAffineTransformEqualToTransform(self.transform, targetTransform)) {
        self.transform = targetTransform;
    }
}

- (void)notifyJutsuIfNeeded:(const VPadItemConfig&)cfg active:(BOOL)active {
    if (cfg.action == VPAD_ACT_GP_LT && self.onJutsuStateChanged) {
        self.onJutsuStateChanged(active);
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
    _latchedBeforePress = NO;
    self.transform = CGAffineTransformIdentity;
    VPadItemConfig cfg = [self currentCfgCopy];
    vpadApplyAction(cfg.action, false);
    [self notifyJutsuIfNeeded:cfg active:NO];
    [self applyVisualConfig:cfg selected:NO editing:[self isEditing]];
}

- (void)pressDownFromSlide {
    VPadItemConfig cfg = [self currentCfgCopy];
    if (cfg.toggleMode || _physicallyHeld) return;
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

// Smart Hybrid Tap/Hold when toggleMode=ON:
// - If already latched ON -> pressing immediately releases it (clean Jutsu cast!).
// - If OFF -> pressing immediately sends DOWN; on lift:
//   * Quick tap (< 240ms) -> stays LATCHED ON (hand-seal mode for 2 thumbs!).
//   * Long hold (>= 240ms) -> releases immediately on lift (classic hold behavior!).
- (void)pressDown {
    VPadItemConfig cfg = [self currentCfgCopy];
    if ([self hapticsEnabled] && _haptics) {
        [_haptics impactOccurred];
        [_haptics prepare];
    }
    _physicallyHeld = YES;
    _pressStartTime = [[NSProcessInfo processInfo] systemUptime];
    if (cfg.toggleMode) {
        _latchedBeforePress = _latchedOn;
        if (_latchedBeforePress) {
            _latchedOn = NO;
            vpadApplyAction(cfg.action, false);
            [self notifyJutsuIfNeeded:cfg active:NO];
        } else {
            _latchedOn = YES;
            vpadApplyAction(cfg.action, true);
            [self notifyJutsuIfNeeded:cfg active:YES];
        }
    } else {
        vpadApplyAction(cfg.action, true);
        [self notifyJutsuIfNeeded:cfg active:YES];
    }
    [self applyVisualConfig:cfg selected:NO editing:NO];
}

- (void)releaseUp {
    VPadItemConfig cfg = [self currentCfgCopy];
    _physicallyHeld = NO;
    if (cfg.toggleMode) {
        NSTimeInterval heldDur = [[NSProcessInfo processInfo] systemUptime] - _pressStartTime;
        if (!_latchedBeforePress && heldDur >= 0.24) {
            // Player held trigger intentionally -> release on lift like normal hold
            _latchedOn = NO;
            vpadApplyAction(cfg.action, false);
            [self notifyJutsuIfNeeded:cfg active:NO];
        }
    } else {
        vpadApplyAction(cfg.action, false);
        [self notifyJutsuIfNeeded:cfg active:NO];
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
        CGFloat hw = btn.bounds.size.width * 0.5 + 5.0;
        CGFloat hh = btn.bounds.size.height * 0.5 + 5.0;
        CGRect hitFrame = CGRectMake(btn.center.x - hw, btn.center.y - hh, hw * 2.0, hh * 2.0);
        if (CGRectContainsPoint(hitFrame, pt)) {
            return btn;
        }
    }
    return nil;
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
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
    (void)event;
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
    (void)event;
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
    (void)event;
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

// ============================================================================
// High-Precision Stick (Cardinal Ticks, Directional Neon Arc, Jutsu Chakra Glow)
// ============================================================================

@interface NarutoCustomStick : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, assign) int controlId;
@property (nonatomic, assign) int axisX;
@property (nonatomic, assign) int axisY;
@property (nonatomic, assign) int clickButton;
@property (nonatomic, assign) BOOL isLeftStick;
@property (nonatomic, assign) BOOL jutsuGlowActive;
@property (nonatomic, strong) UIImpactFeedbackGenerator* haptics;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing;
- (void)setJutsuHighlight:(BOOL)active;
- (void)resetStick;
@end

@implementation NarutoCustomStick {
    CAShapeLayer* _ticksLayer;
    CAShapeLayer* _dirArcLayer;
    UIView* _knobView;
    CAGradientLayer* _knobGrad;
    UIView* _knobInnerRing;
    UIView* _centerDot;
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
    self = [super initWithFrame:CGRectMake(0, 0, 124, 124)];
    if (self) {
        _controlId = ctlId;
        _axisX = axX;
        _axisY = axY;
        _clickButton = btn;
        _isLeftStick = isLeft;
        _jutsuGlowActive = NO;
        _maxRadius = 44.0;
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.clipsToBounds = NO;
        self.layer.borderWidth = 1.5;

        // 4 subtle cardinal ticks (N/E/S/W) for accurate movement & Jutsu hand-seal angles
        _ticksLayer = [CAShapeLayer layer];
        _ticksLayer.fillColor = [UIColor clearColor].CGColor;
        _ticksLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
        _ticksLayer.lineWidth = 1.4;
        _ticksLayer.lineCap = kCALineCapRound;
        [self.layer addSublayer:_ticksLayer];

        // Dynamic glowing direction arc along outer rim (hidden when idle)
        _dirArcLayer = [CAShapeLayer layer];
        _dirArcLayer.fillColor = [UIColor clearColor].CGColor;
        _dirArcLayer.lineWidth = 3.0;
        _dirArcLayer.lineCap = kCALineCapRound;
        _dirArcLayer.opacity = 0.0;
        [self.layer addSublayer:_dirArcLayer];

        _centerDot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 5, 5)];
        _centerDot.layer.cornerRadius = 2.5;
        _centerDot.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.24];
        _centerDot.userInteractionEnabled = NO;
        [self addSubview:_centerDot];

        _knobView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 48, 48)];
        _knobView.center = CGPointMake(62, 62);
        _knobView.layer.borderWidth = 1.8;
        _knobView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.85].CGColor;
        _knobView.userInteractionEnabled = NO;

        _knobGrad = [CAGradientLayer layer];
        _knobGrad.startPoint = CGPointMake(0.5, 0.0);
        _knobGrad.endPoint = CGPointMake(0.5, 1.0);
        _knobGrad.masksToBounds = YES;
        [_knobView.layer insertSublayer:_knobGrad atIndex:0];

        _knobInnerRing = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
        _knobInnerRing.backgroundColor = [UIColor clearColor];
        _knobInnerRing.layer.borderWidth = 1.0;
        _knobInnerRing.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        _knobInnerRing.userInteractionEnabled = NO;
        [_knobView addSubview:_knobInnerRing];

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

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent*)event {
    (void)event;
    if ([self isEditing]) {
        return CGRectContainsPoint(self.bounds, point);
    }
    if ([self isDynamicStick]) {
        CGRect expanded = _isLeftStick
            ? CGRectMake(self.bounds.origin.x - 32.0,
                         self.bounds.origin.y - 16.0,
                         self.bounds.size.width + 44.0,
                         self.bounds.size.height + 44.0)
            : CGRectMake(self.bounds.origin.x - 14.0,
                         self.bounds.origin.y - 14.0,
                         self.bounds.size.width + 28.0,
                         self.bounds.size.height + 32.0);
        return CGRectContainsPoint(expanded, point);
    }
    return CGRectContainsPoint(CGRectInset(self.bounds, -16.0, -16.0), point);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat s = std::min(w, h);
    CGFloat cx = w * 0.5;
    CGFloat cy = h * 0.5;
    _maxRadius = s * 0.37;
    CGFloat ks = s * 0.39;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    // Cardinal tick marks around inner edge
    CGFloat rOuter = s * 0.47;
    CGFloat rInner = s * 0.41;
    UIBezierPath* ticks = [UIBezierPath bezierPath];
    for (int k = 0; k < 4; ++k) {
        CGFloat ang = k * (M_PI * 0.5);
        CGFloat ca = std::cos(ang), sa = std::sin(ang);
        [ticks moveToPoint:CGPointMake(cx + ca * rInner, cy + sa * rInner)];
        [ticks addLineToPoint:CGPointMake(cx + ca * rOuter, cy + sa * rOuter)];
    }
    _ticksLayer.frame = self.bounds;
    _ticksLayer.path = ticks.CGPath;
    _dirArcLayer.frame = self.bounds;

    _centerDot.center = CGPointMake(cx, cy);
    _knobView.bounds = CGRectMake(0, 0, ks, ks);
    _knobView.layer.cornerRadius = ks * 0.5;
    _knobGrad.frame = _knobView.bounds;
    _knobGrad.cornerRadius = ks * 0.5;
    CGFloat innerS = ks * 0.56;
    _knobInnerRing.bounds = CGRectMake(0, 0, innerS, innerS);
    _knobInnerRing.center = CGPointMake(ks * 0.5, ks * 0.5);
    _knobInnerRing.layer.cornerRadius = innerS * 0.5;
    _knobView.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:_knobView.bounds].CGPath;

    if (!_activeTouch) {
        _knobView.center = CGPointMake(cx, cy);
    }
    [CATransaction commit];
}

- (VPadItemConfig)currentCfgCopy {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().items[_controlId];
}

- (void)setJutsuHighlight:(BOOL)active {
    if (_jutsuGlowActive == active) return;
    _jutsuGlowActive = active;
    VPadItemConfig cfg = [self currentCfgCopy];
    [self applyVisualConfig:cfg selected:NO editing:[self isEditing]];
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.25 : cfg.itemAlpha;
    CGFloat s = std::min(self.bounds.size.width, self.bounds.size.height);

    // When Jutsu (LT) is active, both sticks glow in chakra-cyan so hand seals feel super intuitive!
    UIColor* accent = _jutsuGlowActive ? hueColor(1, 1.0) : hueColor(cfg.accentHue, 1.0);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.cornerRadius = (cfg.shape == 0) ? (s * 0.5) : 18.0;
    self.backgroundColor = _jutsuGlowActive
        ? [accent colorWithAlphaComponent:(_activeTouch ? 0.24 : 0.14)]
        : [UIColor colorWithWhite:0.05 alpha:(_activeTouch ? 0.42 : 0.28)];

    if (_activeTouch) {
        _knobGrad.colors = @[
            (id)[accent colorWithAlphaComponent:0.90].CGColor,
            (id)[accent colorWithAlphaComponent:0.55].CGColor
        ];
        _knobView.layer.borderColor = [UIColor whiteColor].CGColor;
        _knobView.layer.shadowColor = accent.CGColor;
        _knobView.layer.shadowOffset = CGSizeZero;
        _knobView.layer.shadowRadius = 7.0;
        _knobView.layer.shadowOpacity = 0.78;
    } else {
        _knobGrad.colors = @[
            (id)[UIColor colorWithWhite:0.24 alpha:0.80].CGColor,
            (id)[UIColor colorWithWhite:0.08 alpha:0.82].CGColor
        ];
        _knobView.layer.borderColor = [accent colorWithAlphaComponent:(_jutsuGlowActive ? 0.96 : 0.82)].CGColor;
        _knobView.layer.shadowOpacity = 0.0;
    }

    _dirArcLayer.strokeColor = [accent colorWithAlphaComponent:0.95].CGColor;
    _ticksLayer.strokeColor = _jutsuGlowActive
        ? [accent colorWithAlphaComponent:0.65].CGColor
        : [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;

    if (editing && sel) {
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.5;
    } else if (_jutsuGlowActive) {
        self.layer.borderColor = [accent colorWithAlphaComponent:0.92].CGColor;
        self.layer.borderWidth = 2.2;
    } else {
        self.layer.borderColor = [accent colorWithAlphaComponent:(_activeTouch ? 0.78 : 0.46)].CGColor;
        self.layer.borderWidth = 1.5;
    }
    [CATransaction commit];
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

- (void)updateDirectionArcAngle:(CGFloat)angle magnitude:(float)mag {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (mag < 0.14f) {
        _dirArcLayer.opacity = 0.0;
    } else {
        CGFloat s = std::min(self.bounds.size.width, self.bounds.size.height);
        CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
        CGFloat halfSpan = 0.48 + 0.22 * mag;
        UIBezierPath* arc = [UIBezierPath bezierPathWithArcCenter:c
                                                           radius:(s * 0.5 - 1.5)
                                                       startAngle:(angle - halfSpan)
                                                         endAngle:(angle + halfSpan)
                                                        clockwise:YES];
        _dirArcLayer.path = arc.CGPath;
        _dirArcLayer.opacity = std::min(1.0f, 0.45f + 0.55f * mag);
    }
    [CATransaction commit];
}

// Smooth radial deadzone + precision curve for walking, sprinting & exact Jutsu hand seals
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
        float curved = std::pow(scaled, 1.12f);
        outX = (float)(dx / dist) * curved;
        outY = (float)(dy / dist) * curved;
        [self updateDirectionArcAngle:std::atan2(dy, dx) magnitude:scaled];
    } else {
        [self updateDirectionArcAngle:0.0 magnitude:0.0f];
    }
    vpadSetAxis(_axisX, outX);
    vpadSetAxis(_axisY, outY);
}

- (void)resetStick {
    _activeTouch = nil;
    [self updateDirectionArcAngle:0.0 magnitude:0.0f];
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
    (void)event;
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
            supLoc.x = safeClamp(supLoc.x, hw + 4, sw * 0.40);
        } else {
            supLoc.x = safeClamp(supLoc.x, sw * 0.56, sw - hw - 4);
        }
        supLoc.y = safeClamp(supLoc.y, sh * 0.40, sh - hh - 4);
        self.center = supLoc;
        loc = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    }
    VPadItemConfig cfg = [self currentCfgCopy];
    [self applyVisualConfig:cfg selected:NO editing:NO];
    [self updateStickFromPoint:loc];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if ([self isEditing] || !_activeTouch) return;
    if ([touches containsObject:_activeTouch]) {
        [self updateStickFromPoint:[_activeTouch locationInView:self]];
    }
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) {
        if ([self isDynamicStick]) self.center = _originCenter;
        [self resetStick];
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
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

// ============================================================================
// Compact Sculpted Cross D-Pad (Zero Box Clutter)
// ============================================================================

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
    self = [super initWithFrame:CGRectMake(0, 0, 76, 76)];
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
            UILabel* l = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 20, 20)];
            l.textAlignment = NSTextAlignmentCenter;
            l.font = [UIFont systemFontOfSize:9.0 weight:UIFontWeightBold];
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
    (void)event;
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
    UIColor* activeCol = hueColor(0, 1.0);
    UIColor* idleCol = [UIColor colorWithWhite:1.0 alpha:0.60];
    BOOL flags[4] = {
        (_currentHat & SDL_HAT_UP) != 0,
        (_currentHat & SDL_HAT_DOWN) != 0,
        (_currentHat & SDL_HAT_LEFT) != 0,
        (_currentHat & SDL_HAT_RIGHT) != 0
    };
    for (int i = 0; i < 4; ++i) {
        UILabel* l = (UILabel*)_dirDots[i];
        l.textColor = flags[i] ? activeCol : idleCol;
        l.transform = flags[i] ? CGAffineTransformMakeScale(1.32, 1.32) : CGAffineTransformIdentity;
    }
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.25 : cfg.itemAlpha;
    UIColor* accent = hueColor(cfg.accentHue, 1.0);
    _crossLayer.fillColor = [UIColor colorWithWhite:0.06 alpha:0.62].CGColor;
    if (editing && sel) {
        _crossLayer.strokeColor = [UIColor whiteColor].CGColor;
        _crossLayer.lineWidth = 2.4;
    } else {
        _crossLayer.strokeColor = [accent colorWithAlphaComponent:0.55].CGColor;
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
    (void)event;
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
    (void)event;
    if ([self isEditing] || !_activeTouch) return;
    if ([touches containsObject:_activeTouch]) {
        [self updateHatFromPoint:[_activeTouch locationInView:self]];
    }
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) [self resetHat];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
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
// Studio Customizer + Unified Top-Right Toolbar (2T | PAD | EDIT)
// ============================================================================

@interface NarutoVPadStudioController : NSObject
@property (nonatomic, strong) UIView* containerView;
@property (nonatomic, strong) UIView* controlsLayer;
@property (nonatomic, strong) NarutoEditGridView* editGridView;
@property (nonatomic, strong) NarutoCameraPadView* cameraPadView;
@property (nonatomic, strong) UIView* topToolbar;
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
@property (nonatomic, strong) UIButton* camSwipeBtn;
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
        [nc addObserver:self selector:@selector(onAppBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
        if (@available(iOS 13.0, *)) {
            [nc addObserver:self selector:@selector(onAppResignOrBackground:)
                       name:UISceneWillDeactivateNotification object:nil];
            [nc addObserver:self selector:@selector(onAppResignOrBackground:)
                       name:UISceneDidEnterBackgroundNotification object:nil];
            [nc addObserver:self selector:@selector(onAppBecomeActive:)
                       name:UISceneDidActivateNotification object:nil];
        }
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
    narutoVpadPauseAllSdlAudio(true);
    if ([NSThread isMainThread]) {
        [self releaseAllControls];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self releaseAllControls];
        });
    }
}

- (void)onAppBecomeActive:(NSNotification*)note {
    (void)note;
    narutoVpadPauseAllSdlAudio(false);
}

- (UIButton*)makePill:(NSString*)title frame:(CGRect)r color:(UIColor*)col action:(SEL)sel compact:(BOOL)compact {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = r;
    b.backgroundColor = compact ? [UIColor clearColor] : [UIColor colorWithWhite:0.10 alpha:0.92];
    b.layer.cornerRadius = compact ? (r.size.height * 0.5) : 7.0;
    b.layer.borderWidth = compact ? 0.0 : 1.0;
    b.layer.borderColor = [col colorWithAlphaComponent:0.55].CGColor;
    [b setTitleColor:col forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:(compact ? 9.5 : 10.2) weight:UIFontWeightBold];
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
    rootContainer.layer.allowsGroupOpacity = NO;
    __weak typeof(self) weakLayoutSelf = self;
    rootContainer.onLayoutChanged = ^{
        __strong typeof(self) s = weakLayoutSelf;
        if (s) [s refreshAll];
    };
    self.containerView = rootContainer;

    self.editGridView = [[NarutoEditGridView alloc] initWithFrame:self.containerView.bounds];
    self.editGridView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.containerView addSubview:self.editGridView];

    self.controlsLayer = [[NarutoPassThroughView alloc] initWithFrame:self.containerView.bounds];
    self.controlsLayer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.controlsLayer.backgroundColor = [UIColor clearColor];
    self.controlsLayer.layer.allowsGroupOpacity = NO;
    [self.containerView addSubview:self.controlsLayer];

    // Background touch-swipe camera pad (index 0 in controlsLayer, strictly under all buttons & sticks)
    self.cameraPadView = [[NarutoCameraPadView alloc] initWithFrame:self.controlsLayer.bounds];
    self.cameraPadView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.controlsLayer addSubview:self.cameraPadView];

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
    void (^jutsuCb)(BOOL) = ^(BOOL active) {
        __strong typeof(self) s = weakSelf;
        if (!s) return;
        if ([s->_views[VPAD_CTL_LSTICK] isKindOfClass:[NarutoCustomStick class]]) {
            [(NarutoCustomStick*)s->_views[VPAD_CTL_LSTICK] setJutsuHighlight:active];
        }
        if ([s->_views[VPAD_CTL_RSTICK] isKindOfClass:[NarutoCustomStick class]]) {
            [(NarutoCustomStick*)s->_views[VPAD_CTL_RSTICK] setJutsuHighlight:active];
        }
    };

    NarutoCustomStick* lstick = [[NarutoCustomStick alloc] initWithControlId:VPAD_CTL_LSTICK
                                                                     axisX:0 axisY:1
                                                               clickButton:7 isLeftStick:YES];
    lstick.onSelectForEdit = selectCb;
    lstick.onMovedForEdit = moveCb;
    _views[VPAD_CTL_LSTICK] = lstick;
    _baseSizes[VPAD_CTL_LSTICK] = CGSizeMake(124, 124);
    [self.controlsLayer addSubview:lstick];

    NarutoCustomStick* rstick = [[NarutoCustomStick alloc] initWithControlId:VPAD_CTL_RSTICK
                                                                     axisX:2 axisY:3
                                                               clickButton:8 isLeftStick:NO];
    rstick.onSelectForEdit = selectCb;
    rstick.onMovedForEdit = moveCb;
    _views[VPAD_CTL_RSTICK] = rstick;
    _baseSizes[VPAD_CTL_RSTICK] = CGSizeMake(90, 90);
    [self.controlsLayer addSubview:rstick];

    NarutoCustomDpad* dpad = [[NarutoCustomDpad alloc] initWithControlId:VPAD_CTL_DPAD];
    dpad.onSelectForEdit = selectCb;
    dpad.onMovedForEdit = moveCb;
    _views[VPAD_CTL_DPAD] = dpad;
    _baseSizes[VPAD_CTL_DPAD] = CGSizeMake(76, 76);
    [self.controlsLayer addSubview:dpad];

    CGSize defBtnSizes[VPAD_CTL_COUNT];
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) defBtnSizes[i] = CGSizeMake(54, 54);
    defBtnSizes[VPAD_CTL_LB]    = CGSizeMake(58, 28);
    defBtnSizes[VPAD_CTL_RB]    = CGSizeMake(58, 28);
    defBtnSizes[VPAD_CTL_LT]    = CGSizeMake(76, 38);
    defBtnSizes[VPAD_CTL_RT]    = CGSizeMake(72, 38);
    defBtnSizes[VPAD_CTL_L3]    = CGSizeMake(40, 24);
    defBtnSizes[VPAD_CTL_R3]    = CGSizeMake(40, 24);
    defBtnSizes[VPAD_CTL_START] = CGSizeMake(56, 22);
    defBtnSizes[VPAD_CTL_BACK]  = CGSizeMake(52, 22);

    for (int i = VPAD_CTL_A; i < VPAD_CTL_COUNT; ++i) {
        NarutoCustomButton* b = [[NarutoCustomButton alloc] initWithControlId:i];
        b.onSelectForEdit = selectCb;
        b.onMovedForEdit = moveCb;
        b.onJutsuStateChanged = jutsuCb;
        _views[i] = b;
        _baseSizes[i] = defBtnSizes[i];
        [self.controlsLayer addSubview:b];
    }

    // Unified sleek top-right floating capsule toolbar (2T | PAD | EDIT)
    self.topToolbar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 126, 22)];
    self.topToolbar.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.68];
    self.topToolbar.layer.cornerRadius = 11.0;
    self.topToolbar.layer.borderWidth = 1.0;
    self.topToolbar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    self.topToolbar.exclusiveTouch = YES;

    self.quickPresetBtn = [self makePill:@"2T"   frame:CGRectMake(2,  1, 36, 20)
                                   color:hueColor(1, 0.96) action:@selector(onQuickCyclePreset) compact:YES];
    self.toggleBtn      = [self makePill:@"PAD"  frame:CGRectMake(40, 1, 40, 20)
                                   color:[UIColor colorWithWhite:0.94 alpha:0.95] action:@selector(onTogglePad) compact:YES];
    self.studioBtn      = [self makePill:@"EDIT" frame:CGRectMake(82, 1, 42, 20)
                                   color:hueColor(0, 0.96) action:@selector(onToggleStudio) compact:YES];
    [self.topToolbar addSubview:self.quickPresetBtn];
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
    self.slotBtn      = [self makePill:@"Slot 1"    frame:CGRectMake(8,   8, 68, 26)
                                 color:[UIColor cyanColor] action:@selector(onCycleSlot) compact:NO];
    self.ctlPickerBtn = [self makePill:@"Ctl: LT"   frame:CGRectMake(80,  8, 76, 26)
                                 color:[UIColor yellowColor] action:@selector(onCycleControl) compact:NO];
    self.bindBtn      = [self makePill:@"Bind: LT"  frame:CGRectMake(160, 8, 88, 26)
                                 color:[UIColor orangeColor] action:@selector(onCycleAction) compact:NO];
    self.shapeBtn     = [self makePill:@"Shape:Rnd" frame:CGRectMake(252, 8, 82, 26)
                                 color:[UIColor whiteColor] action:@selector(onCycleShape) compact:NO];
    self.colorBtn     = [self makePill:@"Color"     frame:CGRectMake(338, 8, 64, 26)
                                 color:[UIColor greenColor] action:@selector(onCycleColor) compact:NO];
    self.infoLbl = [[UILabel alloc] initWithFrame:CGRectMake(408, 8, 204, 26)];
    self.infoLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.infoLbl.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
    self.infoLbl.textAlignment = NSTextAlignmentRight;
    self.infoLbl.text = @"Drag item • Tap to edit";

    // Row 2 (y = 40) — 8 pills cleanly spaced across 620pt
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

    self.topToolbar.center = CGPointMake(rightX - 63.0, topY + 11.0);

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
