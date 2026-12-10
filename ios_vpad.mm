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
        case VPAD_CTL_LT:     return 1; // clean control
        case VPAD_CTL_RT:     return 0; // clean control
        case VPAD_CTL_LSTICK: return 0; // naruto orange
        case VPAD_CTL_RSTICK: return 1; // chakra cyan
        default:              return 5; // clean silver-slate
    }
}

// Slot 1 (Default): "Shinobi 2T@""Shinobi";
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
    return vpadState().profile;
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
        parseProfileDictLocked(0, profDict);
        resetProfileLocked();
        if ([profDict[@"enabled"] respondsToSelector:@selector(boolValue)])
            vpadState().profile.enabled = [profDict[@"enabled"] boolValue];
        if ([profDict[@"snapToGrid"] respondsToSelector:@selector(boolValue)])
            vpadState().profile.snapToGrid = [profDict[@"snapToGrid"] boolValue];
        if ([profDict[@"gridStep"] respondsToSelector:@selector(doubleValue)])
            vpadState().profile.gridStep = std::clamp((CGFloat)[profDict[@"gridStep"] doubleValue], (CGFloat)0.005, (CGFloat)0.1);
        if ([profDict[@"dynamicLeftStick"] respondsToSelector:@selector(boolValue)])
            vpadState().profile.dynamicLeftStick = [profDict[@"dynamicLeftStick"] boolValue];
        if ([profDict[@"dynamicRightStick"] respondsToSelector:@selector(boolValue)])
            vpadState().profile.dynamicRightStick = [profDict[@"dynamicRightStick"] boolValue];
        if ([profDict[@"autoCenterStick"] respondsToSelector:@selector(boolValue)])
            vpadState().profile.autoCenterStick = [profDict[@"autoCenterStick"] boolValue];
        if ([profDict[@"hapticsEnabled"] respondsToSelector:@selector(boolValue)])
            vpadState().profile.hapticsEnabled = [profDict[@"hapticsEnabled"] boolValue];
        if ([profDict[@"cameraSwipeEnabled"] respondsToSelector:@selector(boolValue)])
            vpadState().profile.cameraSwipeEnabled = [profDict[@"cameraSwipeEnabled"] boolValue];
        if ([profDict[@"masterOpacity"] respondsToSelector:@selector(doubleValue)])
            vpadState().profile.masterOpacity = std::clamp((CGFloat)[profDict[@"masterOpacity"] doubleValue], (CGFloat)0.15, (CGFloat)1.0);
        if ([profDict[@"stickDeadzone"] respondsToSelector:@selector(doubleValue)])
            vpadState().profile.stickDeadzone = std::clamp((CGFloat)[profDict[@"stickDeadzone"] doubleValue], (CGFloat)0.0, (CGFloat)0.35);
        NSDictionary* itemsDict = [profDict[@"items"] isKindOfClass:[NSDictionary class]] ? profDict[@"items"] : nil;
        if (itemsDict) {
            for (NSString* k in itemsDict) {
                int idx = controlIndexFromName(k);
                NSDictionary* e = [itemsDict[k] isKindOfClass:[NSDictionary class]] ? itemsDict[k] : nil;
                if (idx < 0 || !e) continue;
                VPadItemConfig& ic = vpadState().profile.items[idx];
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
                    ic.action = std::clamp([e[@"action@""NarutoRise iOS Custom Pad";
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

extern "C" __attribute__((visibility("default@""START";
        fsize = 8.5;
    } else if (cfg.action == VPAD_ACT_GP_BACK) {
        label = @"MAP@""▲", "▼", "◄", "►@""PAD"  frame:CGRectMake(2,  1, 38, 20)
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
