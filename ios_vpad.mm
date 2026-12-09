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
    int shape;      // 0 = circle, 1 = rounded rect
    int accentHue;  // 0 = orange, 1 = cyan, 2 = crimson, 3 = emerald, 4 = gold, 5 = slate
    int action;     // VPadActionKind (for buttons; sticks use axes/click)
};

struct VPadProfile {
    std::string name;
    bool enabled = true;
    bool editMode = false;
    bool snapToGrid = true;
    CGFloat gridStep = 0.025;
    bool dynamicLeftStick = true;
    bool autoCenterStick = true;
    bool hapticsEnabled = true;
    CGFloat masterOpacity = 0.72;
    CGFloat stickDeadzone = 0.08;
    VPadItemConfig items[VPAD_CTL_COUNT];
};

struct VPadState {
    int activeSlot = 0; // 0, 1, 2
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
            return 0;
        default:
            return 1;
    }
}

static int defaultHueFor(int idx) {
    switch (idx) {
        case VPAD_CTL_A:     return 3; // emerald
        case VPAD_CTL_B:     return 2; // crimson
        case VPAD_CTL_X:     return 1; // cyan
        case VPAD_CTL_Y:     return 4; // gold
        case VPAD_CTL_LB:
        case VPAD_CTL_LT:
        case VPAD_CTL_RB:
        case VPAD_CTL_RT:
            return 0; // orange
        default:
            return 5; // slate
    }
}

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
        case VPAD_CTL_LSTICK: cfg.nx = 0.14; cfg.ny = 0.72; cfg.scale = 1.05; break;
        case VPAD_CTL_DPAD:   cfg.nx = 0.16; cfg.ny = 0.34; cfg.scale = 0.95; break;
        case VPAD_CTL_BACK:   cfg.nx = 0.43; cfg.ny = 0.11; cfg.scale = 0.85; break;
        case VPAD_CTL_START:  cfg.nx = 0.57; cfg.ny = 0.11; cfg.scale = 0.85; break;
        case VPAD_CTL_LB:     cfg.nx = 0.14; cfg.ny = 0.13; cfg.scale = 0.95; break;
        case VPAD_CTL_LT:     cfg.nx = 0.26; cfg.ny = 0.13; cfg.scale = 0.95; break;
        case VPAD_CTL_RB:     cfg.nx = 0.86; cfg.ny = 0.13; cfg.scale = 0.95; break;
        case VPAD_CTL_RT:     cfg.nx = 0.74; cfg.ny = 0.13; cfg.scale = 0.95; break;
        case VPAD_CTL_RSTICK: cfg.nx = 0.73; cfg.ny = 0.75; cfg.scale = 1.00; break;
        case VPAD_CTL_Y:      cfg.nx = 0.86; cfg.ny = 0.44; cfg.scale = 1.00; break;
        case VPAD_CTL_X:      cfg.nx = 0.79; cfg.ny = 0.54; cfg.scale = 1.00; break;
        case VPAD_CTL_B:      cfg.nx = 0.93; cfg.ny = 0.54; cfg.scale = 1.00; break;
        case VPAD_CTL_A:      cfg.nx = 0.86; cfg.ny = 0.64; cfg.scale = 1.00; break;
        case VPAD_CTL_L3:     cfg.nx = 0.27; cfg.ny = 0.86; cfg.scale = 0.85; break;
        case VPAD_CTL_R3:     cfg.nx = 0.61; cfg.ny = 0.86; cfg.scale = 0.85; break;
        default:              cfg.nx = 0.50; cfg.ny = 0.50; cfg.scale = 1.00; break;
    }
    return cfg;
}

static void resetSlotLocked(int slotIdx) {
    slotIdx = std::clamp(slotIdx, 0, 2);
    VPadProfile& p = vpadState().slots[slotIdx];
    const char* defaultNames[3] = {"P1 Default", "Jutsu/Claw", "Custom 3"};
    p.name = defaultNames[slotIdx];
    p.enabled = true;
    p.editMode = false;
    p.snapToGrid = true;
    p.gridStep = 0.025;
    p.dynamicLeftStick = true;
    p.autoCenterStick = true;
    p.hapticsEnabled = true;
    p.masterOpacity = 0.72;
    p.stickDeadzone = 0.08;
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) {
        p.items[i] = defaultItemFor(i);
    }
    if (slotIdx == 1) {
        // Preset 2: slightly larger right cluster + dynamic left stick for fast action/jutsu play
        p.items[VPAD_CTL_LSTICK].nx = 0.16;
        p.items[VPAD_CTL_LSTICK].ny = 0.70;
        p.items[VPAD_CTL_LSTICK].scale = 1.15;
        p.items[VPAD_CTL_RSTICK].nx = 0.71;
        p.items[VPAD_CTL_RSTICK].ny = 0.74;
        p.items[VPAD_CTL_RSTICK].scale = 1.08;
        p.items[VPAD_CTL_A].scale = 1.12;
        p.items[VPAD_CTL_B].scale = 1.12;
        p.items[VPAD_CTL_X].scale = 1.12;
        p.items[VPAD_CTL_Y].scale = 1.12;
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
        case 0: return [UIColor colorWithRed:0.96 green:0.45 blue:0.10 alpha:alpha]; // orange
        case 1: return [UIColor colorWithRed:0.12 green:0.72 blue:0.95 alpha:alpha]; // cyan
        case 2: return [UIColor colorWithRed:0.92 green:0.22 blue:0.26 alpha:alpha]; // crimson
        case 3: return [UIColor colorWithRed:0.16 green:0.80 blue:0.44 alpha:alpha]; // emerald
        case 4: return [UIColor colorWithRed:0.95 green:0.76 blue:0.16 alpha:alpha]; // gold
        default:return [UIColor colorWithRed:0.22 green:0.24 blue:0.30 alpha:alpha]; // slate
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
            ic.ny = std::clamp((CGFloat)[e[@"ny"] doubleValue], (CGFloat)0.05, (CGFloat)0.95);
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
        @"autoCenterStick": @(p.autoCenterStick),
        @"hapticsEnabled": @(p.hapticsEnabled),
        @"masterOpacity": @(p.masterOpacity),
        @"stickDeadzone": @(p.stickDeadzone),
        @"items": itemsOut
    };
}

static void loadAllLocked() {
    vpadState().activeSlot = 0;
    for (int s = 0; s < 3; ++s) resetSlotLocked(s);
    vpadState().configPath = resolveConfigPath();
    NSData* data = [NSData dataWithContentsOfFile:@(vpadState().configPath.c_str())];
    if (!data) return;
    NSError* err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary* root = (NSDictionary*)obj;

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

static void saveAllLocked() {
    if (vpadState().configPath.empty()) vpadState().configPath = resolveConfigPath();
    NSDictionary* root = @{
        @"version": @2,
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

static void vpadSetAxis(int axis, float normVal) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    float clamped = std::clamp(normVal, -1.0f, 1.0f);
    Sint16 v = (Sint16)std::lround(clamped * 32767.0f);
    SDL_SetJoystickVirtualAxis(g_sdlVirtJoy, axis, v);
}

static void vpadSetTrigger(int axis, float norm01) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
    float clamped = std::clamp(norm01, 0.0f, 1.0f);
    Sint16 v = (Sint16)std::lround((clamped * 2.0f - 1.0f) * 32767.0f);
    SDL_SetJoystickVirtualAxis(g_sdlVirtJoy, axis, v);
}

static void vpadSetButton(int btnIndex, bool pressed) {
    ensureSDLVirtualJoystick();
    if (!g_sdlVirtJoy) return;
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
// Customizable Controls (Buttons with Toggle/Rebind/Shape/Color + Sticks + DPad)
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
- (void)forceRelease;
@end

@implementation NarutoCustomButton {
    CGPoint _panStartCenter;
    UITouch* _activeTouch;
    BOOL _latchedOn;
    BOOL _physicallyHeld;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectMake(0, 0, 58, 58)];
    if (self) {
        _controlId = ctlId;
        _latchedOn = NO;
        _physicallyHeld = NO;
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        self.titleLabel.adjustsFontSizeToFitWidth = YES;
        self.titleLabel.minimumScaleFactor = 0.65;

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

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.30 : cfg.itemAlpha;
    self.layer.cornerRadius = (cfg.shape == 0) ? (std::min(self.bounds.size.width, self.bounds.size.height) * 0.5) : 12.0;

    NSString* suffix = @"";
    if (cfg.toggleMode) suffix = @" [T]";
    NSString* lbl = [actionLabel(cfg.action) stringByAppendingString:suffix];
    [self setTitle:lbl forState:UIControlStateNormal];

    BOOL activeHighlight = _physicallyHeld || _latchedOn;
    CGFloat fillAlpha = activeHighlight ? 0.92 : 0.76;
    self.backgroundColor = activeHighlight
        ? [UIColor colorWithRed:1.0 green:0.55 blue:0.12 alpha:fillAlpha]
        : hueColor(cfg.accentHue, fillAlpha);

    if (editing && sel) {
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.5;
    } else if (cfg.locked && editing) {
        self.layer.borderColor = [UIColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:0.9].CGColor;
        self.layer.borderWidth = 2.0;
    } else {
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
        self.layer.borderWidth = 1.5;
    }
}

- (void)forceRelease {
    _physicallyHeld = NO;
    _latchedOn = NO;
    VPadItemConfig cfg = [self currentCfgCopy];
    vpadApplyAction(cfg.action, false);
}

- (void)pressDown {
    VPadItemConfig cfg = [self currentCfgCopy];
    if ([self hapticsEnabled] && _haptics) {
        [_haptics impactOccurred];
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

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) {
        if (self.onSelectForEdit) self.onSelectForEdit(_controlId);
        _panStartCenter = self.center;
        return;
    }
    UITouch* t = [touches anyObject];
    if (!t || _activeTouch) return;
    _activeTouch = t;
    [self pressDown];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) {
        _activeTouch = nil;
        [self releaseUp];
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if (!_activeTouch || [touches containsObject:_activeTouch]) {
        _activeTouch = nil;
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
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing;
@end

@implementation NarutoCustomStick {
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
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.layer.borderWidth = 1.5;

        _knobView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 52, 52)];
        _knobView.center = CGPointMake(64, 64);
        _knobView.layer.borderWidth = 1.5;
        _knobView.layer.borderColor = [UIColor whiteColor].CGColor;
        [self addSubview:_knobView];

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        pan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat s = std::min(self.bounds.size.width, self.bounds.size.height);
    self.layer.cornerRadius = (self.layer.cornerRadius > 0) ? self.layer.cornerRadius : (s * 0.5);
    _maxRadius = s * 0.34;
    CGFloat ks = s * 0.40;
    _knobView.frame = CGRectMake(0, 0, ks, ks);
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
    self.alpha = cfg.hidden ? 0.30 : cfg.itemAlpha;
    CGFloat s = std::min(self.bounds.size.width, self.bounds.size.height);
    self.layer.cornerRadius = (cfg.shape == 0) ? (s * 0.5) : 18.0;
    _knobView.layer.cornerRadius = (_knobView.bounds.size.width * 0.5);
    self.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.55];
    _knobView.backgroundColor = hueColor(cfg.accentHue, 0.88);
    if (editing && sel) {
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.5;
    } else {
        self.layer.borderColor = hueColor(cfg.accentHue, 0.65).CGColor;
        self.layer.borderWidth = 1.5;
    }
}

- (BOOL)isEditing {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().editMode;
}

- (BOOL)isDynamicLeft {
    VPadLockGuard lock(g_vpadMtx);
    return _isLeftStick && activeProfileLocked().dynamicLeftStick;
}

- (BOOL)shouldAutoCenter {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().autoCenterStick;
}

- (float)deadzone {
    VPadLockGuard lock(g_vpadMtx);
    return (float)activeProfileLocked().stickDeadzone;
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

    float dz = [self deadzone];
    float nx = (float)(dx / _maxRadius);
    float ny = (float)(dy / _maxRadius);
    if (std::fabs(nx) < dz) nx = 0.0f;
    if (std::fabs(ny) < dz) ny = 0.0f;
    vpadSetAxis(_axisX, nx);
    vpadSetAxis(_axisY, ny);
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
        supLoc.x = safeClamp(supLoc.x, hw + 4, self.superview.bounds.size.width - hw - 4);
        supLoc.y = safeClamp(supLoc.y, hh + 4, self.superview.bounds.size.height - hh - 4);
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
        if ([self isDynamicLeft]) self.center = _originCenter;
        [self resetStick];
    }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if ([self isEditing]) return;
    if ([self isDynamicLeft]) self.center = _originCenter;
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

@interface NarutoCustomDpad : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, assign) int controlId;
@property (nonatomic, copy) void (^onSelectForEdit)(int ctlId);
@property (nonatomic, copy) void (^onMovedForEdit)(int ctlId, CGPoint newCenter);
- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing;
@end

@implementation NarutoCustomDpad {
    UITouch* _activeTouch;
    CGPoint _panStartCenter;
    Uint8 _currentHat;
}

- (instancetype)initWithControlId:(int)ctlId {
    self = [super initWithFrame:CGRectMake(0, 0, 116, 116)];
    if (self) {
        _controlId = ctlId;
        _currentHat = SDL_HAT_CENTERED;
        self.exclusiveTouch = NO;
        self.multipleTouchEnabled = NO;
        self.layer.borderWidth = 1.5;

        UILabel* lbl = [[UILabel alloc] initWithFrame:self.bounds];
        lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.numberOfLines = 3;
        lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.88];
        lbl.font = [UIFont boldSystemFontOfSize:12];
        lbl.text = @"▲\n◄   ►\n▼";
        [self addSubview:lbl];

        UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        pan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (VPadItemConfig)currentCfgCopy {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().items[_controlId];
}

- (void)applyVisualConfig:(const VPadItemConfig&)cfg selected:(BOOL)sel editing:(BOOL)editing {
    self.hidden = (!editing && cfg.hidden);
    self.alpha = cfg.hidden ? 0.30 : cfg.itemAlpha;
    CGFloat s = std::min(self.bounds.size.width, self.bounds.size.height);
    self.layer.cornerRadius = (cfg.shape == 0) ? (s * 0.5) : 16.0;
    self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.65];
    if (editing && sel) {
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.borderWidth = 2.5;
    } else {
        self.layer.borderColor = hueColor(cfg.accentHue, 0.65).CGColor;
        self.layer.borderWidth = 1.5;
    }
}

- (BOOL)isEditing {
    VPadLockGuard lock(g_vpadMtx);
    return activeProfileLocked().editMode;
}

- (void)updateHatFromPoint:(CGPoint)pt {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat dx = (pt.x - w * 0.5) / (w * 0.5);
    CGFloat dy = (pt.y - h * 0.5) / (h * 0.5);
    Uint8 hat = SDL_HAT_CENTERED;
    if (std::hypot(dx, dy) >= 0.20) {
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
// Full Studio Customizer Controller (3 Slots, Rebind, Toggle, Grid, Shape, Color, Scale, Alpha, Deadzone)
// ============================================================================

@interface NarutoVPadStudioController : NSObject
@property (nonatomic, strong) UIView* containerView;
@property (nonatomic, strong) UIView* controlsLayer;
@property (nonatomic, strong) UIView* studioPanel;
@property (nonatomic, strong) UIButton* toggleBtn;
@property (nonatomic, strong) UIButton* studioBtn;
@property (nonatomic, assign) int selectedCtl;

// Row 1: Slot + Selected element + Action bind
@property (nonatomic, strong) UIButton* slotBtn;
@property (nonatomic, strong) UIButton* ctlPickerBtn;
@property (nonatomic, strong) UIButton* bindBtn;
@property (nonatomic, strong) UIButton* shapeBtn;
@property (nonatomic, strong) UIButton* colorBtn;

// Row 2: Modes & behavior
@property (nonatomic, strong) UIButton* toggleModeBtn;
@property (nonatomic, strong) UIButton* hideCtlBtn;
@property (nonatomic, strong) UIButton* lockCtlBtn;
@property (nonatomic, strong) UIButton* snapBtn;
@property (nonatomic, strong) UIButton* dynStickBtn;
@property (nonatomic, strong) UIButton* hapticBtn;

// Row 3: Fine sliders (Size, Item Alpha, Master Alpha, Deadzone) + Reset/Done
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
        _selectedCtl = VPAD_CTL_A;
        {
            VPadLockGuard lock(g_vpadMtx);
            loadAllLocked();
        }
        [self buildUI];
    }
    return self;
}

- (UIButton*)makePill:(NSString*)title frame:(CGRect)r color:(UIColor*)col action:(SEL)sel {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = r;
    b.backgroundColor = [UIColor colorWithWhite:0.14 alpha:0.90];
    b.layer.cornerRadius = 7;
    b.layer.borderWidth = 1;
    b.layer.borderColor = [col colorWithAlphaComponent:0.55].CGColor;
    [b setTitleColor:col forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:10.5];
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
        CGFloat ny = std::clamp(pt.y / h, (CGFloat)0.05, (CGFloat)0.95);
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
    _baseSizes[VPAD_CTL_LSTICK] = CGSizeMake(128, 128);
    [self.controlsLayer addSubview:lstick];

    NarutoCustomStick* rstick = [[NarutoCustomStick alloc] initWithControlId:VPAD_CTL_RSTICK
                                                                     axisX:2 axisY:3
                                                               clickButton:8 isLeftStick:NO];
    rstick.onSelectForEdit = selectCb;
    rstick.onMovedForEdit = moveCb;
    _views[VPAD_CTL_RSTICK] = rstick;
    _baseSizes[VPAD_CTL_RSTICK] = CGSizeMake(116, 116);
    [self.controlsLayer addSubview:rstick];

    NarutoCustomDpad* dpad = [[NarutoCustomDpad alloc] initWithControlId:VPAD_CTL_DPAD];
    dpad.onSelectForEdit = selectCb;
    dpad.onMovedForEdit = moveCb;
    _views[VPAD_CTL_DPAD] = dpad;
    _baseSizes[VPAD_CTL_DPAD] = CGSizeMake(116, 116);
    [self.controlsLayer addSubview:dpad];

    CGSize defBtnSizes[VPAD_CTL_COUNT];
    for (int i = 0; i < VPAD_CTL_COUNT; ++i) defBtnSizes[i] = CGSizeMake(58, 58);
    defBtnSizes[VPAD_CTL_LB] = CGSizeMake(62, 36);
    defBtnSizes[VPAD_CTL_RB] = CGSizeMake(62, 36);
    defBtnSizes[VPAD_CTL_LT] = CGSizeMake(62, 36);
    defBtnSizes[VPAD_CTL_RT] = CGSizeMake(62, 36);
    defBtnSizes[VPAD_CTL_L3] = CGSizeMake(46, 34);
    defBtnSizes[VPAD_CTL_R3] = CGSizeMake(46, 34);
    defBtnSizes[VPAD_CTL_START] = CGSizeMake(64, 32);
    defBtnSizes[VPAD_CTL_BACK]  = CGSizeMake(64, 32);

    for (int i = VPAD_CTL_A; i < VPAD_CTL_COUNT; ++i) {
        NarutoCustomButton* b = [[NarutoCustomButton alloc] initWithControlId:i];
        b.onSelectForEdit = selectCb;
        b.onMovedForEdit = moveCb;
        _views[i] = b;
        _baseSizes[i] = defBtnSizes[i];
        [self.controlsLayer addSubview:b];
    }

    // Top-right corner compact triggers
    self.toggleBtn = [self makePill:@"PAD: ON" frame:CGRectMake(0, 0, 68, 28)
                              color:[UIColor whiteColor] action:@selector(onTogglePad)];
    self.studioBtn = [self makePill:@"STUDIO" frame:CGRectMake(0, 0, 68, 28)
                              color:[UIColor orangeColor] action:@selector(onToggleStudio)];
    [self.containerView addSubview:self.toggleBtn];
    [self.containerView addSubview:self.studioBtn];

    // Full multi-row Studio Customizer bar
    CGFloat pw = 620, ph = 112;
    self.studioPanel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, pw, ph)];
    self.studioPanel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.93];
    self.studioPanel.layer.cornerRadius = 12;
    self.studioPanel.layer.borderWidth = 1.5;
    self.studioPanel.layer.borderColor = [UIColor orangeColor].CGColor;
    self.studioPanel.hidden = YES;

    // Row 1 (y = 8)
    self.slotBtn = [self makePill:@"Slot 1" frame:CGRectMake(8, 8, 66, 26)
                            color:[UIColor cyanColor] action:@selector(onCycleSlot)];
    self.ctlPickerBtn = [self makePill:@"Ctl: A" frame:CGRectMake(78, 8, 74, 26)
                               color:[UIColor yellowColor] action:@selector(onCycleControl)];
    self.bindBtn = [self makePill:@"Bind: A" frame:CGRectMake(156, 8, 88, 26)
                          color:[UIColor orangeColor] action:@selector(onCycleAction)];
    self.shapeBtn = [self makePill:@"Shape:Rnd" frame:CGRectMake(248, 8, 84, 26)
                           color:[UIColor whiteColor] action:@selector(onCycleShape)];
    self.colorBtn = [self makePill:@"Color" frame:CGRectMake(336, 8, 66, 26)
                           color:[UIColor greenColor] action:@selector(onCycleColor)];
    self.infoLbl = [[UILabel alloc] initWithFrame:CGRectMake(408, 8, 204, 26)];
    self.infoLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.infoLbl.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
    self.infoLbl.textAlignment = NSTextAlignmentRight;
    self.infoLbl.text = @"Drag item • Tap to edit";

    // Row 2 (y = 40)
    self.toggleModeBtn = [self makePill:@"Toggle:OFF" frame:CGRectMake(8, 40, 90, 26)
                                color:[UIColor whiteColor] action:@selector(onToggleMode)];
    self.hideCtlBtn    = [self makePill:@"Show:YES" frame:CGRectMake(104, 40, 82, 26)
                                color:[UIColor whiteColor] action:@selector(onToggleHideCtl)];
    self.lockCtlBtn    = [self makePill:@"Lock:NO" frame:CGRectMake(192, 40, 82, 26)
                                color:[UIColor whiteColor] action:@selector(onToggleLockCtl)];
    self.snapBtn       = [self makePill:@"Grid:ON" frame:CGRectMake(280, 40, 82, 26)
                                color:[UIColor cyanColor] action:@selector(onToggleSnap)];
    self.dynStickBtn   = [self makePill:@"DynL:ON" frame:CGRectMake(368, 40, 82, 26)
                                color:[UIColor cyanColor] action:@selector(onToggleDynStick)];
    self.hapticBtn     = [self makePill:@"Vib:ON" frame:CGRectMake(456, 40, 74, 26)
                                color:[UIColor greenColor] action:@selector(onToggleHaptic)];
    UIButton* resetBtn = [self makePill:@"Reset" frame:CGRectMake(536, 40, 76, 26)
                               color:[UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:1.0]
                               action:@selector(onResetSlot)];

    // Row 3 (y = 74): Size, ItemAlpha, MasterAlpha, Deadzone + Save/Close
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
                              color:[UIColor greenColor] action:@selector(onSaveAndExit)];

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

- (void)releaseAllLatchedButtons {
    for (int i = VPAD_CTL_A; i < VPAD_CTL_COUNT; ++i) {
        if ([_views[i] isKindOfClass:[NarutoCustomButton class]]) {
            [(NarutoCustomButton*)_views[i] forceRelease];
        }
    }
}

- (void)syncControlsToSelected {
    VPadLockGuard lock(g_vpadMtx);
    int sIdx = std::clamp(vpadState().activeSlot, 0, 2);
    const VPadProfile& p = vpadState().slots[sIdx];
    int cIdx = std::clamp(self.selectedCtl, 0, (int)VPAD_CTL_COUNT - 1);
    const VPadItemConfig& ic = p.items[cIdx];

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
    [self.dynStickBtn setTitle:(p.dynamicLeftStick ? @"DynL:ON" : @"DynL:OFF") forState:UIControlStateNormal];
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
    if (!nowOn) [self releaseAllLatchedButtons];
    [self.toggleBtn setTitle:(nowOn ? @"PAD: ON" : @"PAD: OFF") forState:UIControlStateNormal];
    self.studioPanel.hidden = YES;
    [self.studioBtn setTitle:@"STUDIO" forState:UIControlStateNormal];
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
    [self releaseAllLatchedButtons];
    [self.toggleBtn setTitle:@"PAD: ON" forState:UIControlStateNormal];
    self.studioPanel.hidden = !nowEdit;
    [self.studioBtn setTitle:(nowEdit ? @"CLOSE" : @"STUDIO") forState:UIControlStateNormal];
    [self syncControlsToSelected];
    [self refreshAll];
    if (!nowEdit) {
        VPadLockGuard lock(g_vpadMtx);
        saveAllLocked();
    }
}

- (void)onCycleSlot {
    [self releaseAllLatchedButtons];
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
    [self releaseAllLatchedButtons];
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
    [self releaseAllLatchedButtons];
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
        activeProfileLocked().dynamicLeftStick = !activeProfileLocked().dynamicLeftStick;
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
    [self releaseAllLatchedButtons];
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
    [self.studioBtn setTitle:@"STUDIO" forState:UIControlStateNormal];
    [self refreshAll];
}

- (void)refreshAll {
    CGFloat w = std::max((CGFloat)1.0, self.containerView.bounds.size.width);
    CGFloat h = std::max((CGFloat)1.0, self.containerView.bounds.size.height);

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) safe = self.containerView.safeAreaInsets;
    CGFloat topY = std::max((CGFloat)10.0, safe.top + 6.0);
    CGFloat rightX = w - std::max((CGFloat)10.0, safe.right + 8.0);

    self.studioBtn.center = CGPointMake(rightX - 34.0, topY + 14.0);
    self.toggleBtn.center = CGPointMake(rightX - 108.0, topY + 14.0);
    CGFloat panelScale = (w < 636.0) ? std::max((CGFloat)0.55, (w - 16.0) / 620.0) : 1.0;
    self.studioPanel.transform = CGAffineTransformMakeScale(panelScale, panelScale);
    self.studioPanel.center = CGPointMake(w * 0.5, topY + 66.0 * panelScale);

    bool enabled = true;
    bool editing = false;
    CGFloat masterOp = 0.72;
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
        v.frame = CGRectMake(0, 0, bw, bh);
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
                    if (win.isKeyWindow) { targetWin = win; break; }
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
    [targetWin bringSubviewToFront:self.containerView];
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

extern "C" void naruto_ios_vpad_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[NarutoVPadStudioController shared] installIfNeeded];
    });
}

__attribute__((constructor))
static void naruto_ios_vpad_ctor(void) {
    /* Never touch UIKit or C++ globals synchronously inside dyld constructors.
       Wait until UIApplicationMain starts the main runloop. */
    naruto_ios_vpad_init();
}

#endif // TARGET_OS_IPHONE
