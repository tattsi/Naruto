// Native Apple Metal 3 backend for Naruto: Rise of a Ninja (iOS / Apple A19).
// Bypasses MoltenVK & Plume completely: direct MTLDevice, Tier 2 Argument Buffers,
// offline-compiled NarutoShaders.metallib, MTLBinaryArchive disk cache, UMA zero-copy
// buffers/textures, Sticky Depth/Color TBDR pass merging, hardware MSAA resolve,
// and optional MetalFX Spatial Upscaling (NARUTO_IOS_METALFX=1).
#include <TargetConditionals.h>
#if defined(__APPLE__) && TARGET_OS_IPHONE

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include "gpu/backend/backend.h"
#include "gpu/backend/lifecycle.h"
#include "gpu/backend/output_plan.h"
#include "gpu/backend/pipeline_keys.h"
#include "gpu/backend/pipeline_set.h"
#include "gpu/backend/reconfigure.h"
#include "gpu/backend/regions.h"
#include "gpu/common/title_loading.h"
#include "gpu/d3d/init/initializer_services.h"
#include "gpu/diagnostics/profile.h"
#include "gpu/shaders/package.h"

#include <rex/logging.h>
#include <rex/runtime.h>
#include <rex/thread.h>

#include <fmt/format.h>
#include <fmt/ranges.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <regex>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <os/proc.h>
#include <pthread.h>
#include <sys/resource.h>
#include <time.h>

extern "C" void naruto_ios_gpu_register_idle_fn(void (*fn)(void*), void* ctx);
extern "C" void naruto_ios_gpu_enter(void);
extern "C" void naruto_ios_gpu_leave(void);
extern "C" void naruto_ios_gpu_wait_if_paused(void);
extern "C" bool naruto_ios_gpu_is_paused(void);
extern "C" void naruto_ios_note_frame_present(void);
extern "C" void naruto_ios_set_fps_hud_enabled(bool enabled);
extern "C" int naruto_ios_get_thermal_state(void);
extern "C" const void* naruto_ios_ensure_metal_layer(const void* handle);
extern "C" int naruto_ios_get_metalfx_enabled(void);
extern "C" void naruto_ios_set_metalfx_enabled(int enabled);
extern "C" int naruto_ios_get_msaa_mode(void);
extern "C" void naruto_ios_set_msaa_mode(int samples);
extern "C" int naruto_ios_get_wide_mode(void);
extern "C" void naruto_ios_set_wide_mode(int mode);
extern "C" int naruto_ios_get_metal_hud_enabled(void);
extern "C" void naruto_ios_set_metal_hud_enabled(int enabled);
extern "C" int naruto_ios_get_fps_meter_enabled(void);
extern "C" void naruto_ios_set_fps_meter_enabled(int enabled);
extern "C" int naruto_ios_get_draw_dist_mode(void);
extern "C" void naruto_ios_set_draw_dist_mode(int mode);
extern "C" int naruto_ios_get_fps_cap_mode(void);
extern "C" void naruto_ios_set_fps_cap_mode(int fps);
extern "C" int naruto_ios_is_metal_backend_active(void);
extern "C" __attribute__((weak)) uint32_t naruto_ios_get_engine_pace_rate(void);
#if defined(NARUTO_IOS_PGO_GENERATE)
extern "C" int __llvm_profile_write_file(void);
#endif

// ============================================================================
// Live iOS Display & HUD Settings (v13.6: Thermal-Linked MetalFX, Direct-Scanout WIDE,
// FPS Meter, Apple Metal HUD) — Single Source of Truth in Documents/user/ios_toggles.cfg
// ============================================================================
namespace {

std::mutex g_ios_toggle_mtx;
std::atomic<int> g_ios_metalfx_mode{-1};  // 0=OFF (1-pass bilinear), 1=MetalFX Spatial
std::atomic<int> g_ios_msaa_mode{-1};     // 1=1x (Fast 60 FPS), 2=2x, 4=4x Native
std::atomic<bool> g_ios_msaa_explicit{false};
std::atomic<int> g_ios_wide_mode{-1};     // 0=16:9, 1=Stretch
std::atomic<int> g_ios_metal_hud_on{-1};
std::atomic<int> g_ios_fps_meter_on{-1};
std::atomic<int> g_ios_draw_dist_mode{-1};  // 0=Ultra(100%), 1=High(80%), 2=Med(65%), 3=Low(50%)
std::atomic<int> g_ios_fps_cap_mode{-1};    // 60 or 30
std::atomic<int> g_ios_metal_backend_active{0};
__weak CAMetalLayer* g_ios_active_metal_layer = nil;

std::string ResolveIosTogglesPath() {
  if (const char* home = std::getenv("HOME"); home && home[0]) {
    std::filesystem::path dir = std::filesystem::path(home) / "Documents/user";
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);
    return (dir / "ios_toggles.cfg").string();
  }
  return "/tmp/ios_toggles.cfg";
}

int ParseToggleBool(const char* val, int defVal) {
  if (!val || !val[0]) return defVal;
  if (val[0] == '0' || val[0] == 'f' || val[0] == 'F' || val[0] == 'n' || val[0] == 'N') return 0;
  if (val[0] == '1' || val[0] == 't' || val[0] == 'T' || val[0] == 'y' || val[0] == 'Y') return 1;
  if (std::strcmp(val, "off") == 0 || std::strcmp(val, "OFF") == 0) return 0;
  if (std::strcmp(val, "on") == 0 || std::strcmp(val, "ON") == 0) return 1;
  return defVal;
}

void InitIosTogglesLocked() {
  if (g_ios_metalfx_mode.load(std::memory_order_relaxed) >= 0) return;

  // Priority: defaults < ios_toggles.cfg < ios_env.txt (already applied into getenv by ios_bootstrap.c)
  int fx = 0;    // Default: 0 = OFF (pure 1-pass hardware bilinear, fastest)
  int msaa = 1;  // Default: 1 = 1x MSAA (stops A19 4x MSAA clock drop, locked 60 FPS)
  int wide = 1;  // Default: 1 = Stretch (Direct Scanout, 0=16:9)
  int mhud = 0;
  int fps = 1;
  int dd = 2;     // Default: 2 = Med (65% smart size-aware Konoha Draw Distance)
  int fcap = 60;  // Default: 60 FPS (switchable live to 30 FPS)

  const std::string path = ResolveIosTogglesPath();
  if (FILE* f = std::fopen(path.c_str(), "r")) {
    char line[512];
    while (std::fgets(line, sizeof(line), f)) {
      char* s = line;
      while (*s == ' ' || *s == '\t') ++s;
      if (*s == '\0' || *s == '#' || *s == '\n' || *s == '\r') continue;
      char* eq = std::strchr(s, '=');
      if (!eq) continue;
      *eq = '\0';
      char* kEnd = eq;
      while (kEnd > s && (kEnd[-1] == ' ' || kEnd[-1] == '\t')) *--kEnd = '\0';
      char* val = eq + 1;
      while (*val == ' ' || *val == '\t') ++val;
      char* end = val + std::strlen(val);
      while (end > val && (end[-1] == '\n' || end[-1] == '\r' || end[-1] == ' ' || end[-1] == '\t')) *--end = '\0';

      if (std::strcmp(s, "NARUTO_IOS_METALFX") == 0) {
        fx = (val[0] == '2') ? 0 : ParseToggleBool(val, fx);  // legacy CAS=2 -> OFF=0
      } else if (std::strcmp(s, "MSAA") == 0 || std::strcmp(s, "NARUTO_IOS_MSAA") == 0) {
        const int mv = int(std::strtol(val, nullptr, 10));
        if (mv == 1 || mv == 2 || mv == 4) msaa = mv;
      } else if (std::strcmp(s, "WIDE") == 0) {
        wide = (val[0] == '2') ? 1 : ParseToggleBool(val, wide);  // legacy Zoom=2 -> Stretch=1
      } else if (std::strcmp(s, "MTL_HUD") == 0 || std::strcmp(s, "MTL_HUD_ENABLED") == 0) {
        mhud = ParseToggleBool(val, mhud);
      } else if (std::strcmp(s, "FPS") == 0 || std::strcmp(s, "NARUTO_IOS_FPS_HUD") == 0) {
        fps = ParseToggleBool(val, fps);
      } else if (std::strcmp(s, "DRAW_DIST") == 0 || std::strcmp(s, "NARUTO_IOS_DRAW_DIST") == 0) {
        const int dv = int(std::strtol(val, nullptr, 10));
        if (dv >= 0 && dv <= 3) dd = dv;
      } else if (std::strcmp(s, "FPS_CAP") == 0 || std::strcmp(s, "NARUTO_IOS_FPS_CAP") == 0) {
        const int fv = int(std::strtol(val, nullptr, 10));
        if (fv == 30 || fv == 60) fcap = fv;
      }
    }
    std::fclose(f);
  }

  if (const char* env_fx = std::getenv("NARUTO_IOS_METALFX"); env_fx && env_fx[0]) {
    fx = (env_fx[0] == '2') ? 0 : ParseToggleBool(env_fx, fx);
  }
  if (const char* env_msaa = std::getenv("NARUTO_IOS_MSAA"); env_msaa && env_msaa[0]) {
    const int mv = int(std::strtol(env_msaa, nullptr, 10));
    if (mv == 1 || mv == 2 || mv == 4) msaa = mv;
  }
  if (const char* env_wide = std::getenv("NARUTO_IOS_WIDE"); env_wide && env_wide[0]) {
    wide = (env_wide[0] == '2') ? 1 : ParseToggleBool(env_wide, wide);
  }
  if (const char* env_hud = std::getenv("MTL_HUD_ENABLED"); env_hud && env_hud[0]) {
    mhud = ParseToggleBool(env_hud, mhud);
  }
  if (const char* env_fps = std::getenv("NARUTO_IOS_FPS_HUD"); env_fps && env_fps[0]) {
    fps = ParseToggleBool(env_fps, fps);
  }
  if (const char* env_dd = std::getenv("NARUTO_IOS_DRAW_DIST"); env_dd && env_dd[0]) {
    const int dv = int(std::strtol(env_dd, nullptr, 10));
    if (dv >= 0 && dv <= 3) dd = dv;
  }
  if (const char* env_fc = std::getenv("NARUTO_IOS_FPS_CAP"); env_fc && env_fc[0]) {
    const int fv = int(std::strtol(env_fc, nullptr, 10));
    if (fv == 30 || fv == 60) fcap = fv;
  }

  g_ios_metalfx_mode.store(fx ? 1 : 0, std::memory_order_release);
  g_ios_msaa_mode.store(msaa, std::memory_order_release);
  g_ios_wide_mode.store(wide ? 1 : 0, std::memory_order_release);
  g_ios_metal_hud_on.store(mhud ? 1 : 0, std::memory_order_release);
  g_ios_fps_meter_on.store(fps ? 1 : 0, std::memory_order_release);
  g_ios_draw_dist_mode.store(dd, std::memory_order_release);
  g_ios_fps_cap_mode.store(fcap, std::memory_order_release);
  naruto_ios_set_fps_hud_enabled(fps != 0);
}

void PersistIosTogglesLocked() {
  const std::string path = ResolveIosTogglesPath();
  std::vector<std::string> preserved;
  if (FILE* f = std::fopen(path.c_str(), "r")) {
    char line[512];
    while (std::fgets(line, sizeof(line), f)) {
      std::string s(line);
      while (!s.empty() && (s.back() == '\n' || s.back() == '\r')) s.pop_back();
      if (s.empty() ||
          s.rfind("# Managed by NarutoRise", 0) == 0 ||
          s.rfind("NARUTO_IOS_METALFX=", 0) == 0 ||
          s.rfind("DRS=", 0) == 0 ||
          s.rfind("NARUTO_IOS_DRS=", 0) == 0 ||
          s.rfind("MSAA=", 0) == 0 ||
          s.rfind("NARUTO_IOS_MSAA=", 0) == 0 ||
          s.rfind("MTL_HUD_ENABLED=", 0) == 0 ||
          s.rfind("MTL_HUD=", 0) == 0 ||
          s.rfind("NARUTO_IOS_FPS_HUD=", 0) == 0 ||
          s.rfind("FPS=", 0) == 0 ||
          s.rfind("DRAW_DIST=", 0) == 0 ||
          s.rfind("NARUTO_IOS_DRAW_DIST=", 0) == 0 ||
          s.rfind("FPS_CAP=", 0) == 0 ||
          s.rfind("NARUTO_IOS_FPS_CAP=", 0) == 0 ||
          s.rfind("WIDE=", 0) == 0) {
        continue;
      }
      preserved.push_back(std::move(s));
    }
    std::fclose(f);
  }
  const std::string tmp = path + ".tmp";
  if (FILE* f = std::fopen(tmp.c_str(), "w")) {
    std::fprintf(f, "# Managed by NarutoRise iOS v23.16 (unified toggles)\n");
    for (const auto& l : preserved) std::fprintf(f, "%s\n", l.c_str());
    std::fprintf(f, "WIDE=%d\n", g_ios_wide_mode.load(std::memory_order_relaxed) ? 1 : 0);
    std::fprintf(f, "FPS=%d\n", g_ios_fps_meter_on.load(std::memory_order_relaxed) ? 1 : 0);
    std::fprintf(f, "MTL_HUD=%d\n", g_ios_metal_hud_on.load(std::memory_order_relaxed) ? 1 : 0);
    std::fprintf(f, "NARUTO_IOS_METALFX=%d\n", g_ios_metalfx_mode.load(std::memory_order_relaxed) ? 1 : 0);
    std::fprintf(f, "DRAW_DIST=%d\n", std::clamp(g_ios_draw_dist_mode.load(std::memory_order_relaxed), 0, 3));
    std::fprintf(f, "FPS_CAP=%d\n", (g_ios_fps_cap_mode.load(std::memory_order_relaxed) == 30) ? 30 : 60);
    if (g_ios_msaa_explicit.load(std::memory_order_relaxed)) {
      std::fprintf(f, "MSAA=%d\n", g_ios_msaa_mode.load(std::memory_order_relaxed));
    }
    std::fclose(f);
    std::rename(tmp.c_str(), path.c_str());
  }
}

void NotifyIosTogglesChanged() {
  void (^postBlock)(void) = ^{
    [[NSNotificationCenter defaultCenter] postNotificationName:@"NarutoIosTogglesDidChangeNotification" object:nil];
  };
  if ([NSThread isMainThread]) {
    postBlock();
  } else {
    dispatch_async(dispatch_get_main_queue(), postBlock);
  }
}

void ApplyMetalHudOnLayerRecursive(CALayer* layer, bool enabled) {
  if (!layer) return;
  if ([layer isKindOfClass:[CAMetalLayer class]]) {
    SEL setHudSel = NSSelectorFromString(@"setDeveloperHUDProperties:");
    if ([layer respondsToSelector:setHudSel]) {
      NSDictionary* props = enabled ? @{@"mode": @"default"} : @{@"mode": @"disabled"};
      ((void (*)(id, SEL, id))objc_msgSend)(layer, setHudSel, props);
    }
  }
  for (CALayer* sub in layer.sublayers) {
    ApplyMetalHudOnLayerRecursive(sub, enabled);
  }
}

void ApplyMetalHudLive(CAMetalLayer* preferredLayer, bool enabled) {
  CAMetalLayer* target = preferredLayer;
  void (^applyBlock)(void) = ^{
    bool applied = false;
    if (target) {
      SEL setHudSel = NSSelectorFromString(@"setDeveloperHUDProperties:");
      if ([target respondsToSelector:setHudSel]) {
        NSDictionary* props = enabled ? @{@"mode": @"default"} : @{@"mode": @"disabled"};
        ((void (*)(id, SEL, id))objc_msgSend)(target, setHudSel, props);
        applied = true;
      }
    }
    if (!applied) {
      if (@available(iOS 13.0, *)) {
        for (UIScene* scene in [UIApplication sharedApplication].connectedScenes) {
          if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow* win in ((UIWindowScene*)scene).windows) {
              ApplyMetalHudOnLayerRecursive(win.layer, enabled);
            }
          }
        }
      }
    }
  };
  if ([NSThread isMainThread]) {
    applyBlock();
  } else {
    dispatch_async(dispatch_get_main_queue(), applyBlock);
  }
}

void ApplyFpsMeterLive(bool enabled) {
  naruto_ios_set_fps_hud_enabled(enabled);
  NotifyIosTogglesChanged();
}

}  // namespace

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_is_metal_backend_active(void) {
  return g_ios_metal_backend_active.load(std::memory_order_acquire);
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_metalfx_enabled(void) {
  int v = g_ios_metalfx_mode.load(std::memory_order_acquire);
  if (v < 0) {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    v = g_ios_metalfx_mode.load(std::memory_order_acquire);
  }
  return v ? 1 : 0;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_metalfx_enabled(int mode) {
  const int v = (mode == 1) ? 1 : 0;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_metalfx_mode.store(v, std::memory_order_release);
    char buf[4];
    std::snprintf(buf, sizeof(buf), "%d", v);
    setenv("NARUTO_IOS_METALFX", buf, 1);
    PersistIosTogglesLocked();
  }
  NotifyIosTogglesChanged();
  std::fprintf(stderr, "[ios_settings] MetalFX -> %s\n", v ? "ON" : "OFF");
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_msaa_mode(void) {
  int v = g_ios_msaa_mode.load(std::memory_order_acquire);
  if (v < 0) {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    v = g_ios_msaa_mode.load(std::memory_order_acquire);
  }
  return (v == 1 || v == 2 || v == 4) ? v : 1;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_msaa_mode(int samples) {
  const int v = (samples == 2 || samples == 4) ? samples : 1;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_msaa_mode.store(v, std::memory_order_release);
    g_ios_msaa_explicit.store(true, std::memory_order_release);
    char buf[8];
    std::snprintf(buf, sizeof(buf), "%d", v);
    setenv("NARUTO_IOS_MSAA", buf, 1);
    PersistIosTogglesLocked();
  }
  NotifyIosTogglesChanged();
  std::fprintf(stderr, "[ios_settings] MSAA -> %dx\n", v);
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_wide_mode(void) {
  int v = g_ios_wide_mode.load(std::memory_order_acquire);
  if (v < 0) {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    v = g_ios_wide_mode.load(std::memory_order_acquire);
  }
  return v ? 1 : 0;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_wide_mode(int mode) {
  const int v = mode ? 1 : 0;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_wide_mode.store(v, std::memory_order_release);
    char buf[4];
    std::snprintf(buf, sizeof(buf), "%d", v);
    setenv("NARUTO_IOS_WIDE", buf, 1);
    PersistIosTogglesLocked();
  }
  NotifyIosTogglesChanged();
  std::fprintf(stderr, "[ios_settings] Wide Screen -> %s\n", v ? "Stretch" : "16:9");
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_metal_hud_enabled(void) {
  int v = g_ios_metal_hud_on.load(std::memory_order_acquire);
  if (v < 0) {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    v = g_ios_metal_hud_on.load(std::memory_order_acquire);
  }
  return v ? 1 : 0;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_metal_hud_enabled(int enabled) {
  const int v = enabled ? 1 : 0;
  CAMetalLayer* layer = nil;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_metal_hud_on.store(v, std::memory_order_release);
    if (v) setenv("MTL_HUD_ENABLED", "1", 1);
    else unsetenv("MTL_HUD_ENABLED");
    PersistIosTogglesLocked();
    layer = g_ios_active_metal_layer;
  }
  ApplyMetalHudLive(layer, v != 0);
  NotifyIosTogglesChanged();
  std::fprintf(stderr, "[ios_settings] Metal HUD -> %s\n", v ? "ON" : "OFF");
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_fps_meter_enabled(void) {
  int v = g_ios_fps_meter_on.load(std::memory_order_acquire);
  if (v < 0) {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    v = g_ios_fps_meter_on.load(std::memory_order_acquire);
  }
  return v ? 1 : 0;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_fps_meter_enabled(int enabled) {
  const int v = enabled ? 1 : 0;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_fps_meter_on.store(v, std::memory_order_release);
    setenv("NARUTO_IOS_FPS_HUD", v ? "1" : "0", 1);
    PersistIosTogglesLocked();
  }
  ApplyFpsMeterLive(v != 0);
  std::fprintf(stderr, "[ios_settings] FPS Meter -> %s\n", v ? "ON" : "OFF");
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_draw_dist_mode(void) {
  int v = g_ios_draw_dist_mode.load(std::memory_order_relaxed);
  if (__builtin_expect(v < 0, 0)) {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    v = g_ios_draw_dist_mode.load(std::memory_order_acquire);
  }
  return v;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_draw_dist_mode(int mode) {
  const int v = std::clamp(mode, 0, 3);
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_draw_dist_mode.store(v, std::memory_order_release);
    char buf[8];
    std::snprintf(buf, sizeof(buf), "%d", v);
    setenv("NARUTO_IOS_DRAW_DIST", buf, 1);
    PersistIosTogglesLocked();
  }
  NotifyIosTogglesChanged();
  static const char* kNames[4] = {"Ultra(100%)", "High(80%)", "Med(65%)", "Low(50%)"};
  std::fprintf(stderr, "[ios_settings] Draw Distance -> %s (%d)\n", kNames[v], v);
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_fps_cap_mode(void) {
  int v = g_ios_fps_cap_mode.load(std::memory_order_relaxed);
  if (__builtin_expect(v < 0, 0)) {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    v = g_ios_fps_cap_mode.load(std::memory_order_acquire);
  }
  return (v == 30) ? 30 : 60;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_fps_cap_mode(int fps) {
  const int v = (fps == 30) ? 30 : 60;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_fps_cap_mode.store(v, std::memory_order_release);
    char buf[8];
    std::snprintf(buf, sizeof(buf), "%d", v);
    setenv("NARUTO_IOS_FPS_CAP", buf, 1);
    PersistIosTogglesLocked();
  }
  NotifyIosTogglesChanged();
  std::fprintf(stderr, "[ios_settings] FPS Cap -> %d FPS\n", v);
}


// ============================================================================
// v23.13 Fixed 60 Hz ProMotion Pin (CADisplayLink, 100% iOS 27.2 safe)
// Requests CAFrameRateRangeMake(60, 60, 60) on the main run loop without
// attaching to CAMetalLayer (zero conflict with -nextDrawable on iOS 27+).
// ============================================================================
@interface NarutoFixed60HzTick : NSObject
- (void)onTick:(CADisplayLink*)link;
@end

@implementation NarutoFixed60HzTick
- (void)onTick:(CADisplayLink*)link {
  (void)link;
}
@end

@interface NarutoFixed60HzPin : NSObject
- (instancetype)init;
- (void)setPaused:(BOOL)paused;
- (void)invalidate;
@end

@implementation NarutoFixed60HzPin {
  std::mutex _mtx;
  CADisplayLink* _link;
  NarutoFixed60HzTick* _tick;
  id _resignObs;
  id _bgObs;
  id _activeObs;
  id _sceneDeactObs;
  id _sceneBgObs;
  id _sceneActObs;
  bool _stopped;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _stopped = false;
    _tick = [NarutoFixed60HzTick new];
    __weak typeof(self) weakSelf = self;
    void (^setupBlock)(void) = ^{
      NarutoFixed60HzPin* strongSelf = weakSelf;
      if (!strongSelf) return;
      {
        std::lock_guard<std::mutex> lk(strongSelf->_mtx);
        if (strongSelf->_stopped) return;
      }
      CADisplayLink* link = [CADisplayLink displayLinkWithTarget:strongSelf->_tick selector:@selector(onTick:)];
      if (@available(iOS 15.0, *)) {
        link.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 60.0f, 60.0f);
      } else {
        link.preferredFramesPerSecond = 60;
      }
      [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
      bool discard = false;
      {
        std::lock_guard<std::mutex> lk(strongSelf->_mtx);
        if (strongSelf->_stopped) {
          discard = true;
        } else {
          strongSelf->_link = link;
        }
      }
      if (discard) [link invalidate];
    };
    if ([NSThread isMainThread]) {
      setupBlock();
    } else {
      dispatch_async(dispatch_get_main_queue(), setupBlock);
    }
    NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
    std::lock_guard<std::mutex> lk(_mtx);
    _resignObs = [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
      (void)n;
      [weakSelf setPaused:YES];
    }];
    _bgObs = [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
      (void)n;
      [weakSelf setPaused:YES];
    }];
    _activeObs = [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
      (void)n;
      [weakSelf setPaused:NO];
    }];
    if (@available(iOS 13.0, *)) {
      _sceneDeactObs = [nc addObserverForName:UISceneWillDeactivateNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
        (void)n;
        [weakSelf setPaused:YES];
      }];
      _sceneBgObs = [nc addObserverForName:UISceneDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
        (void)n;
        [weakSelf setPaused:YES];
      }];
      _sceneActObs = [nc addObserverForName:UISceneDidActivateNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
        (void)n;
        [weakSelf setPaused:NO];
      }];
    }
  }
  return self;
}

- (void)setPaused:(BOOL)paused {
  CADisplayLink* link = nil;
  {
    std::lock_guard<std::mutex> lk(_mtx);
    if (_stopped) return;
    link = _link;
  }
  if (!link) return;
  if ([NSThread isMainThread]) {
    link.paused = paused;
  } else {
    dispatch_async(dispatch_get_main_queue(), ^{
      link.paused = paused;
    });
  }
}

- (void)invalidate {
  CADisplayLink* link = nil;
  id o1 = nil, o2 = nil, o3 = nil, o4 = nil, o5 = nil, o6 = nil;
  {
    std::lock_guard<std::mutex> lk(_mtx);
    if (_stopped) return;
    _stopped = true;
    link = _link; _link = nil;
    o1 = _resignObs;     _resignObs = nil;
    o2 = _bgObs;         _bgObs = nil;
    o3 = _activeObs;     _activeObs = nil;
    o4 = _sceneDeactObs; _sceneDeactObs = nil;
    o5 = _sceneBgObs;    _sceneBgObs = nil;
    o6 = _sceneActObs;   _sceneActObs = nil;
  }
  NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
  if (o1) [nc removeObserver:o1];
  if (o2) [nc removeObserver:o2];
  if (o3) [nc removeObserver:o3];
  if (o4) [nc removeObserver:o4];
  if (o5) [nc removeObserver:o5];
  if (o6) [nc removeObserver:o6];
  if (link) {
    if ([NSThread isMainThread]) {
      [link invalidate];
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        [link invalidate];
      });
    }
  }
}

- (void)dealloc {
  [self invalidate];
}

@end

// ============================================================================
// v23.13 Fixed-60Hz CAMetalDisplayLink Host (opt-in via NARUTO_IOS_DISPLAYLINK=1)
// Locked strictly to 60 Hz (no 48Hz/30Hz switching).
// ============================================================================
API_AVAILABLE(ios(17.0))
@interface NarutoMetalDisplayLinkHost : NSObject <CAMetalDisplayLinkDelegate>
- (instancetype)initWithMetalLayer:(CAMetalLayer*)layer;
- (id<CAMetalDrawable>)acquireDrawableWithTimeoutMs:(int)timeoutMs;
- (void)setPreferredLatency:(float)lat;
- (void)setPaused:(BOOL)paused;
- (void)invalidate;
@end

API_AVAILABLE(ios(17.0))
@implementation NarutoMetalDisplayLinkHost {
  CAMetalLayer* _layer;
  CAMetalDisplayLink* _link;
  NSThread* _thread;
  CFRunLoopRef _runLoop;
  id<CAMetalDrawable> _drawable;
  id _resignObs;
  id _bgObs;
  id _activeObs;
  id _sceneDeactObs;
  id _sceneBgObs;
  id _sceneActObs;
  std::mutex _mtx;
  std::condition_variable _cv;
  bool _ready;
  bool _stopped;
  bool _paused;
  float _prefLatency;
  uint64_t _lastAcquireNs;
}

- (instancetype)initWithMetalLayer:(CAMetalLayer*)layer {
  self = [super init];
  if (self) {
    _layer = layer;
    _runLoop = nullptr;
    _ready = false;
    _stopped = false;
    _paused = false;
    _prefLatency = 1.0f;
    _lastAcquireNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    _thread = [[NSThread alloc] initWithTarget:self selector:@selector(runLoopMain) object:nil];
    _thread.name = @"NarutoMetalDisplayLink";
    [_thread start];
    {
      std::unique_lock<std::mutex> lk(_mtx);
      _cv.wait_for(lk, std::chrono::milliseconds(500), [&] { return _ready || _stopped; });
    }
    NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
    __weak typeof(self) weakSelf = self;
    _resignObs = [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
      (void)n;
      [weakSelf setPaused:YES];
    }];
    _bgObs = [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
      (void)n;
      [weakSelf setPaused:YES];
    }];
    _activeObs = [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
      (void)n;
      [weakSelf setPaused:NO];
    }];
    if (@available(iOS 13.0, *)) {
      _sceneDeactObs = [nc addObserverForName:UISceneWillDeactivateNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
        (void)n;
        [weakSelf setPaused:YES];
      }];
      _sceneBgObs = [nc addObserverForName:UISceneDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
        (void)n;
        [weakSelf setPaused:YES];
      }];
      _sceneActObs = [nc addObserverForName:UISceneDidActivateNotification object:nil queue:nil usingBlock:^(NSNotification* n) {
        (void)n;
        [weakSelf setPaused:NO];
      }];
    }
  }
  return self;
}

- (void)runLoopMain {
  @autoreleasepool {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_setname_np("NarutoMetalDL");
    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFRetain(rl);
    CAMetalDisplayLink* link = [[CAMetalDisplayLink alloc] initWithMetalLayer:_layer];
    link.delegate = self;
    link.preferredFrameLatency = _prefLatency;
    link.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 60.0f, 60.0f);
    [link addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSRunLoopCommonModes];
    {
      std::lock_guard<std::mutex> lk(_mtx);
      _runLoop = rl;
      _link = link;
      _ready = true;
    }
    _cv.notify_all();
    CFRunLoopRun();
    {
      std::lock_guard<std::mutex> lk(_mtx);
      _link = nil;
      _runLoop = nullptr;
      _stopped = true;
      _drawable = nil;
    }
    _cv.notify_all();
    CFRelease(rl);
  }
}

- (void)metalDisplayLink:(CAMetalDisplayLink*)link needsUpdate:(CAMetalDisplayLinkUpdate*)update {
  (void)link;
  if (naruto_ios_gpu_is_paused()) return;
  const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  {
    std::lock_guard<std::mutex> lk(_mtx);
    if (_stopped || _paused) return;
    if (_drawable != nil && nowNs > _lastAcquireNs && (nowNs - _lastAcquireNs) > 200000000ULL) {
      return;
    }
  }
  id<CAMetalDrawable> d = update.drawable;
  if (!d) return;
  {
    std::lock_guard<std::mutex> lk(_mtx);
    if (_stopped || _paused) return;
    _drawable = d;
  }
  _cv.notify_one();
}

- (id<CAMetalDrawable>)acquireDrawableWithTimeoutMs:(int)timeoutMs {
  std::unique_lock<std::mutex> lk(_mtx);
  if (_stopped || _paused) return nil;
  _lastAcquireNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  if (!_drawable) {
    _cv.wait_for(lk, std::chrono::milliseconds(timeoutMs), [&] {
      return _drawable != nil || _stopped || _paused;
    });
  }
  id<CAMetalDrawable> out = _drawable;
  _drawable = nil;
  return out;
}

- (void)setPreferredLatency:(float)lat {
  const float clamped = (lat <= 1.5f) ? 1.0f : 2.0f;
  CFRunLoopRef rl = nullptr;
  CAMetalDisplayLink* link = nil;
  {
    std::lock_guard<std::mutex> lk(_mtx);
    if (_stopped || std::fabs(_prefLatency - clamped) < 0.1f) return;
    _prefLatency = clamped;
    rl = _runLoop;
    link = _link;
    if (rl) CFRetain(rl);
  }
  if (rl && link) {
    CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
      link.preferredFrameLatency = clamped;
    });
    CFRunLoopWakeUp(rl);
    CFRelease(rl);
  }
}

- (void)setPaused:(BOOL)paused {
  CFRunLoopRef rl = nullptr;
  CAMetalDisplayLink* link = nil;
  {
    std::lock_guard<std::mutex> lk(_mtx);
    if (_stopped) return;
    _paused = (paused == YES);
    if (_paused) _drawable = nil;
    rl = _runLoop;
    link = _link;
    if (rl) CFRetain(rl);
  }
  _cv.notify_all();
  if (rl && link) {
    CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
      link.paused = paused;
    });
    CFRunLoopWakeUp(rl);
    CFRelease(rl);
  }
}

- (void)invalidate {
  NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
  if (_resignObs)     { [nc removeObserver:_resignObs];     _resignObs = nil; }
  if (_bgObs)         { [nc removeObserver:_bgObs];         _bgObs = nil; }
  if (_activeObs)     { [nc removeObserver:_activeObs];     _activeObs = nil; }
  if (_sceneDeactObs) { [nc removeObserver:_sceneDeactObs]; _sceneDeactObs = nil; }
  if (_sceneBgObs)    { [nc removeObserver:_sceneBgObs];    _sceneBgObs = nil; }
  if (_sceneActObs)   { [nc removeObserver:_sceneActObs];   _sceneActObs = nil; }
  CFRunLoopRef rl = nullptr;
  CAMetalDisplayLink* link = nil;
  {
    std::lock_guard<std::mutex> lk(_mtx);
    _stopped = true;
    _paused = true;
    _drawable = nil;
    rl = _runLoop;
    link = _link;
    if (rl) CFRetain(rl);
  }
  _cv.notify_all();
  if (rl) {
    CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
      if (link) [link invalidate];
      CFRunLoopStop(rl);
    });
    CFRunLoopWakeUp(rl);
    CFRelease(rl);
  }
}

- (void)dealloc {
  [self invalidate];
}

@end

namespace gpu::metal {
namespace {

constexpr std::chrono::milliseconds kWaitBudget{5000};
constexpr size_t kUploadPageBytes = size_t(8) << 20;  // 8 MiB UMA shared upload page
constexpr size_t kUploadAlign = 64;                   // Apple Silicon L1 cacheline alignment (iOS Metal min=4B)
constexpr uint64_t kBatchOperationsMax = 8192;

// C++23 concept-dispatched FrameEvent signaling (works regardless of Event wrapper shape)
template <typename Ev>
inline void SignalFrameEvent(Ev& ev) {
  if (!ev) return;
  if constexpr (requires { ev.Set(); }) {
    ev.Set();
  } else if constexpr (requires { ev->Set(); }) {
    ev->Set();
  } else if constexpr (requires { ev.Signal(); }) {
    ev.Signal();
  } else if constexpr (requires { ev->Signal(); }) {
    ev->Signal();
  } else if constexpr (requires { ev.set(); }) {
    ev.set();
  } else if constexpr (requires { ev->set(); }) {
    ev->set();
  } else if constexpr (requires { ev(); }) {
    ev();
  }
}

inline bool MetalError(std::string& evidence, const char* reason, int64_t code = -1) {
  static std::atomic<uint32_t> s_err_logs{0};
  const uint32_t n = s_err_logs.fetch_add(1, std::memory_order_relaxed) + 1;
  if (n <= 64u) {
    std::fprintf(stderr, "[ios_metal][ERR #%u] %s (code=%lld)\n", n, reason, (long long)code);
  }
  evidence = fmt::format("{{\"reason\":\"{}\",\"metal_code\":{}}}", reason, code);
  return false;
}

inline std::string JsonText(std::string_view text) {
  std::string out;
  for (char c : text.substr(0, 256)) {
    if (static_cast<unsigned char>(c) < 32 || static_cast<unsigned char>(c) > 126) {
      out += '?';
      continue;
    }
    if (c == '"' || c == '\\') out += '\\';
    out += c;
  }
  return out;
}

inline std::string SanitizeFunctionName(const std::string& key) {
  // Strip optional "+specN" suffix (SPIR-V / Metal uses function_constant(0) instead).
  const size_t plus = key.find('+');
  const std::string_view base = (plus == std::string::npos) ? std::string_view(key) : std::string_view(key.data(), plus);
  std::string out = "msl_";
  out.reserve(base.size() + 4);
  for (char c : base) {
    const bool alnum = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
    out.push_back(alnum ? c : '_');
  }
  return out;
}

inline uint64_t MetalPipelineKey(const ShaderRef& vs, const ShaderRef& ps, uint64_t layout_id,
                                 const std::array<uint32_t, 21>& state) {
  uint64_t hash = PipelineKey(vs.key, ps.key, layout_id, state);
  const uint32_t spec[]{vs.spec_mask, vs.spec_value & vs.spec_mask,
                        ps.spec_mask, ps.spec_value & ps.spec_mask};
  for (uint32_t value : spec) {
    for (unsigned i = 0; i < 4; ++i) {
      hash ^= (value >> (8 * i)) & 255u;
      hash *= 0x100000001B3ull;
    }
  }
  return hash;
}

inline uint64_t MetalPipelineKey(const PipelineDesc& d) {
  return MetalPipelineKey(d.vs, d.ps, d.layout_id, d.state);
}

inline size_t HashWords(const uint64_t* words, size_t count) {
  uint64_t h = 0xCBF29CE484222325ull;
  for (size_t i = 0; i < count; ++i) {
    h ^= words[i];
    h *= 0x100000001B3ull;
  }
  h ^= h >> 30;
  h *= 0xBF58476D1CE4E5B9ull;
  h ^= h >> 27;
  h *= 0x94D049BB133111EBull;
  return size_t(h ^ (h >> 31));
}

inline uint64_t FastMix64(uint64_t a, uint64_t b) {
  __uint128_t r = static_cast<__uint128_t>(a) * static_cast<__uint128_t>(b);
  return static_cast<uint64_t>(r) ^ static_cast<uint64_t>(r >> 64);
}

inline uint64_t FastHashBytes64(uint64_t seed, const uint8_t* data, size_t len) {
  uint64_t h = seed ^ FastMix64(len, 0x9E3779B97F4A7C15ull);
  size_t i = 0;
  while (i + 16 <= len) {
    uint64_t a = 0, b = 0;
    std::memcpy(&a, data + i, 8);
    std::memcpy(&b, data + i + 8, 8);
    h = FastMix64(a ^ 0xA0761D6478BD642Full, b ^ h);
    i += 16;
  }
  if (i + 8 <= len) {
    uint64_t a = 0;
    std::memcpy(&a, data + i, 8);
    h = FastMix64(a ^ 0xE7037ED1A0B428DBull, h);
    i += 8;
  }
  if (i < len) {
    uint64_t tail = 0;
    std::memcpy(&tail, data + i, len - i);
    h = FastMix64(tail ^ 0x8EBC6AF09C88C6E3ull, h);
  }
  return h ? h : 1ull;
}


inline void DecodeRgb565(uint16_t c, uint8_t out[4]) {
  uint8_t r = uint8_t((c >> 11) & 31u);
  uint8_t g = uint8_t((c >> 5) & 63u);
  uint8_t b = uint8_t(c & 31u);
  out[0] = uint8_t((r << 3) | (r >> 2));
  out[1] = uint8_t((g << 2) | (g >> 4));
  out[2] = uint8_t((b << 3) | (b >> 2));
  out[3] = 255u;
}

inline void DecodeBcAlphaBlock(const uint8_t* blk, uint8_t out[16]) {
  uint8_t a[8];
  a[0] = blk[0];
  a[1] = blk[1];
  if (a[0] > a[1]) {
    for (int i = 1; i <= 6; ++i) a[i + 1] = uint8_t(((7 - i) * a[0] + i * a[1] + 3) / 7);
  } else {
    for (int i = 1; i <= 4; ++i) a[i + 1] = uint8_t(((5 - i) * a[0] + i * a[1] + 2) / 5);
    a[6] = 0u;
    a[7] = 255u;
  }
  uint64_t bits = 0;
  for (int i = 0; i < 6; ++i) bits |= uint64_t(blk[2 + i]) << (8 * i);
  for (int i = 0; i < 16; ++i) out[i] = a[(bits >> (3 * i)) & 7u];
}

inline void DecodeBcToRgba8(TextureFormat fmt, const uint8_t* src, uint32_t w, uint32_t h,
                            uint32_t src_row_bytes, std::vector<uint8_t>& dst) {
  dst.resize(size_t(w) * h * 4u);
  const uint32_t bw = (w + 3u) >> 2;
  const uint32_t bh = (h + 3u) >> 2;
  const uint32_t bsz = (fmt == TextureFormat::kBC1Unorm) ? 8u : 16u;
  for (uint32_t by = 0; by < bh; ++by) {
    const uint8_t* row = src + size_t(by) * src_row_bytes;
    for (uint32_t bx = 0; bx < bw; ++bx) {
      const uint8_t* blk = row + size_t(bx) * bsz;
      if (fmt == TextureFormat::kBC5Unorm) {
        uint8_t ch_r[16], ch_g[16];
        DecodeBcAlphaBlock(blk, ch_r);
        DecodeBcAlphaBlock(blk + 8, ch_g);
        for (uint32_t py = 0; py < 4; ++py) {
          const uint32_t y = by * 4 + py;
          if (y >= h) break;
          for (uint32_t px = 0; px < 4; ++px) {
            const uint32_t x = bx * 4 + px;
            if (x >= w) break;
            uint8_t* o = dst.data() + (size_t(y) * w + x) * 4u;
            o[0] = ch_r[py * 4 + px];
            o[1] = ch_g[py * 4 + px];
            o[2] = 0u;
            o[3] = 255u;
          }
        }
        continue;
      }
      uint8_t alpha[16];
      const uint8_t* cblk = blk;
      if (fmt == TextureFormat::kBC3Unorm) {
        DecodeBcAlphaBlock(blk, alpha);
        cblk = blk + 8;
      }
      const uint16_t c0 = uint16_t(cblk[0] | (uint16_t(cblk[1]) << 8));
      const uint16_t c1 = uint16_t(cblk[2] | (uint16_t(cblk[3]) << 8));
      uint8_t pal[4][4];
      DecodeRgb565(c0, pal[0]);
      DecodeRgb565(c1, pal[1]);
      if (fmt == TextureFormat::kBC3Unorm || c0 > c1) {
        for (int k = 0; k < 3; ++k) {
          pal[2][k] = uint8_t((2 * pal[0][k] + pal[1][k] + 1) / 3);
          pal[3][k] = uint8_t((pal[0][k] + 2 * pal[1][k] + 1) / 3);
        }
        pal[2][3] = pal[3][3] = 255u;
      } else {
        for (int k = 0; k < 3; ++k) {
          pal[2][k] = uint8_t((pal[0][k] + pal[1][k]) >> 1);
          pal[3][k] = 0u;
        }
        pal[2][3] = 255u;
        pal[3][3] = 0u;
      }
      const uint32_t idx = uint32_t(cblk[4]) | (uint32_t(cblk[5]) << 8) |
                           (uint32_t(cblk[6]) << 16) | (uint32_t(cblk[7]) << 24);
      for (uint32_t py = 0; py < 4; ++py) {
        const uint32_t y = by * 4 + py;
        if (y >= h) break;
        for (uint32_t px = 0; px < 4; ++px) {
          const uint32_t x = bx * 4 + px;
          if (x >= w) break;
          const uint32_t pi = py * 4 + px;
          const uint32_t code = (idx >> (2 * pi)) & 3u;
          uint8_t* o = dst.data() + (size_t(y) * w + x) * 4u;
          o[0] = pal[code][0];
          o[1] = pal[code][1];
          o[2] = pal[code][2];
          o[3] = (fmt == TextureFormat::kBC3Unorm) ? alpha[pi] : pal[code][3];
        }
      }
    }
  }
}

inline bool IsBcTextureFormat(TextureFormat f) {
  return f == TextureFormat::kBC1Unorm || f == TextureFormat::kBC3Unorm || f == TextureFormat::kBC5Unorm;
}

inline MTLPixelFormat MetalPixelFormat(TextureFormat format) {
  switch (format) {
    case TextureFormat::kR32G32B32A32Float: return MTLPixelFormatRGBA32Float;
    case TextureFormat::kR16G16B16A16Float: return MTLPixelFormatRGBA16Float;
    case TextureFormat::kR32G32Float:       return MTLPixelFormatRG32Float;
    case TextureFormat::kR8G8B8A8Unorm:     return MTLPixelFormatRGBA8Unorm;
    case TextureFormat::kR32Float:          return MTLPixelFormatR32Float;
    case TextureFormat::kR8G8Unorm:         return MTLPixelFormatRG8Unorm;
    case TextureFormat::kR8Unorm:           return MTLPixelFormatR8Unorm;
    case TextureFormat::kBC1Unorm:          return MTLPixelFormatBC1_RGBA;
    case TextureFormat::kBC3Unorm:          return MTLPixelFormatBC3_RGBA;
    case TextureFormat::kBC5Unorm:          return MTLPixelFormatBC5_RGUnorm;
    case TextureFormat::kB5G6R5Unorm:       return MTLPixelFormatB5G6R5Unorm;
    case TextureFormat::kUnknown: break;
  }
  return MTLPixelFormatInvalid;
}

inline MTLTextureSwizzle MetalSwizzle(Swizzle s) {
  switch (s) {
    case Swizzle::kR:    return MTLTextureSwizzleRed;
    case Swizzle::kG:    return MTLTextureSwizzleGreen;
    case Swizzle::kB:    return MTLTextureSwizzleBlue;
    case Swizzle::kA:    return MTLTextureSwizzleAlpha;
    case Swizzle::kZero: return MTLTextureSwizzleZero;
    case Swizzle::kOne:  return MTLTextureSwizzleOne;
  }
  return MTLTextureSwizzleRed;
}

inline MTLTextureSwizzleChannels MetalSwizzleChannels(const ComponentMapping& m) {
  return MTLTextureSwizzleChannelsMake(
      MetalSwizzle(m[0]), MetalSwizzle(m[1]), MetalSwizzle(m[2]), MetalSwizzle(m[3]));
}

inline MTLVertexFormat MetalVertexFormat(VertexFormat f) {
  switch (f) {
    case VertexFormat::kR32G32B32A32Float: return MTLVertexFormatFloat4;
    case VertexFormat::kR32G32B32A32Uint:  return MTLVertexFormatUInt4;
    case VertexFormat::kR32G32B32Float:    return MTLVertexFormatFloat3;
    case VertexFormat::kR32G32B32Uint:     return MTLVertexFormatUInt3;
    case VertexFormat::kR16G16B16A16Float: return MTLVertexFormatHalf4;
    case VertexFormat::kR16G16B16A16Unorm: return MTLVertexFormatUShort4Normalized;
    case VertexFormat::kR16G16B16A16Uint:  return MTLVertexFormatUShort4;
    case VertexFormat::kR16G16B16A16Snorm: return MTLVertexFormatShort4Normalized;
    case VertexFormat::kR16G16B16A16Sint:  return MTLVertexFormatShort4;
    case VertexFormat::kR32G32Float:       return MTLVertexFormatFloat2;
    case VertexFormat::kR32G32Uint:        return MTLVertexFormatUInt2;
    case VertexFormat::kR8G8B8A8Unorm:     return MTLVertexFormatUChar4Normalized;
    case VertexFormat::kR8G8B8A8Uint:      return MTLVertexFormatUChar4;
    case VertexFormat::kR8G8B8A8Snorm:     return MTLVertexFormatChar4Normalized;
    case VertexFormat::kR8G8B8A8Sint:      return MTLVertexFormatChar4;
    case VertexFormat::kR16G16Float:       return MTLVertexFormatHalf2;
    case VertexFormat::kR16G16Unorm:       return MTLVertexFormatUShort2Normalized;
    case VertexFormat::kR16G16Uint:        return MTLVertexFormatUShort2;
    case VertexFormat::kR16G16Snorm:       return MTLVertexFormatShort2Normalized;
    case VertexFormat::kR16G16Sint:        return MTLVertexFormatShort2;
    case VertexFormat::kR32Float:          return MTLVertexFormatFloat;
    case VertexFormat::kR32Uint:           return MTLVertexFormatUInt;
    default: return MTLVertexFormatInvalid;
  }
}

inline MTLBlendFactor MetalBlendFactor(uint32_t value, bool alpha, bool& ok) {
  switch (value) {
    case 0: return MTLBlendFactorZero;
    case 1: return MTLBlendFactorOne;
    case 4: return alpha ? MTLBlendFactorSourceAlpha : MTLBlendFactorSourceColor;
    case 5: return alpha ? MTLBlendFactorOneMinusSourceAlpha : MTLBlendFactorOneMinusSourceColor;
    case 6: return MTLBlendFactorSourceAlpha;
    case 7: return MTLBlendFactorOneMinusSourceAlpha;
    case 8: return alpha ? MTLBlendFactorDestinationAlpha : MTLBlendFactorDestinationColor;
    case 9: return alpha ? MTLBlendFactorOneMinusDestinationAlpha : MTLBlendFactorOneMinusDestinationColor;
    case 10: return MTLBlendFactorDestinationAlpha;
    case 11: return MTLBlendFactorOneMinusDestinationAlpha;
    case 12:
    case 14: return alpha ? MTLBlendFactorBlendAlpha : MTLBlendFactorBlendColor;
    case 13:
    case 15: return alpha ? MTLBlendFactorOneMinusBlendAlpha : MTLBlendFactorOneMinusBlendColor;
    case 16: return MTLBlendFactorSourceAlphaSaturated;
    default: ok = false; return MTLBlendFactorOne;
  }
}

inline MTLBlendOperation MetalBlendOp(uint32_t value, bool& ok) {
  constexpr MTLBlendOperation ops[]{
      MTLBlendOperationAdd,
      MTLBlendOperationSubtract,
      MTLBlendOperationMin,
      MTLBlendOperationMax,
      MTLBlendOperationReverseSubtract,
  };
  if (value < std::size(ops)) return ops[value];
  ok = false;
  return MTLBlendOperationAdd;
}

inline MTLCompareFunction MetalCompare(uint32_t value) {
  constexpr MTLCompareFunction fns[]{
      MTLCompareFunctionNever,
      MTLCompareFunctionLess,
      MTLCompareFunctionEqual,
      MTLCompareFunctionLessEqual,
      MTLCompareFunctionGreater,
      MTLCompareFunctionNotEqual,
      MTLCompareFunctionGreaterEqual,
      MTLCompareFunctionAlways,
  };
  return fns[value & 7u];
}

inline MTLStencilOperation MetalStencilOp(uint32_t value) {
  constexpr MTLStencilOperation ops[]{
      MTLStencilOperationKeep,
      MTLStencilOperationZero,
      MTLStencilOperationReplace,
      MTLStencilOperationIncrementClamp,
      MTLStencilOperationDecrementClamp,
      MTLStencilOperationInvert,
      MTLStencilOperationIncrementWrap,
      MTLStencilOperationDecrementWrap,
  };
  return ops[value & 7u];
}

inline MTLSamplerAddressMode MetalAddressMode(AddressMode mode) {
  switch (mode) {
    case AddressMode::kWrap:       return MTLSamplerAddressModeRepeat;
    case AddressMode::kMirror:     return MTLSamplerAddressModeMirrorRepeat;
    case AddressMode::kClamp:      return MTLSamplerAddressModeClampToEdge;
    case AddressMode::kBorder:     return MTLSamplerAddressModeClampToBorderColor;
    case AddressMode::kMirrorOnce: return MTLSamplerAddressModeMirrorClampToEdge;
  }
  return MTLSamplerAddressModeRepeat;
}

inline bool ApplyDrawConstants(std::span<const uint8_t> whole, std::span<const uint8_t> delta,
                               std::array<uint8_t, 4096>& block, uint16_t& out_chunk_mask) {
  out_chunk_mask = 0;
  if (whole.size() == block.size()) {
    if (!delta.empty()) return false;
    for (unsigned c = 0; c < 16; ++c) {
      const size_t off = size_t(c) * 256;
      if (std::memcmp(block.data() + off, whole.data() + off, 256) != 0) {
        std::memcpy(block.data() + off, whole.data() + off, 256);
        out_chunk_mask |= uint16_t(1u << c);
      }
    }
    return true;
  }
  if (!whole.empty()) return false;
  size_t at = 0;
  while (at + 4 <= delta.size()) {
    uint16_t first = 0, count = 0;
    std::memcpy(&first, delta.data() + at, 2);
    std::memcpy(&count, delta.data() + at + 2, 2);
    const size_t sz = size_t(count) * 16;
    if (!count || size_t(first) + count > 256 || at + 4 + sz > delta.size()) return false;
    uint8_t* dst = block.data() + size_t(first) * 16;
    const uint8_t* src = delta.data() + at + 4;
    if (std::memcmp(dst, src, sz) != 0) {
      std::memcpy(dst, src, sz);
      const uint32_t c0 = uint32_t(first) >> 4;
      const uint32_t c1 = uint32_t(first + count - 1u) >> 4;
      for (uint32_t c = c0; c <= c1 && c < 16u; ++c) out_chunk_mask |= uint16_t(1u << c);
    }
    at += 4 + sz;
  }
  return at == delta.size();
}

// v23.12 Exact SPIR-V Constant Range Analyzer: handles DXC vk::RawBufferLoad (OpIAdd + OpConvertUToPtr),
// PhysicalStorageBuffer OpAccessChain/OpPtrAccessChain, OpCompositeExtract, and strict dynamic bailout.
// expected_member: 0 = vs_const (byte 0), 1 = ps_const (byte 8).
inline uint16_t ParseSpirvMaxConstBytes(const std::vector<uint8_t>& code, uint32_t expected_member,
                                        uint8_t* out_bail_reason = nullptr) {
  auto bail = [&](uint8_t r) -> uint16_t {
    if (out_bail_reason) *out_bail_reason = r;
    return 4096u;
  };
  if (out_bail_reason) *out_bail_reason = 0u;
  if (code.size() < 20 || (code.size() & 3u) != 0) return bail(1u);
  const auto* w = reinterpret_cast<const uint32_t*>(code.data());
  if (w[0] != 0x07230203u) return bail(1u);
  const size_t nwords = code.size() / 4;

  struct TypeInfo {
    uint8_t kind = 0;  // 1=int32, 2=int64, 3=scalar_other, 4=vec, 5=mat, 6=arr, 7=struct, 8=ptr
    uint32_t elem_ty = 0;
    uint32_t count = 0;
    uint32_t size_bytes = 0;
    uint32_t stride_bytes = 0;
    uint32_t storage_class = 0;
    std::vector<uint32_t> members;
  };
  struct PtrTrack {
    uint32_t pointee_ty = 0;
    uint64_t byte_off = 0;
  };

  std::unordered_map<uint32_t, uint32_t> array_stride_dec;
  std::unordered_map<uint64_t, uint32_t> member_offset_dec;
  std::unordered_map<uint32_t, TypeInfo> types;
  std::unordered_map<uint32_t, uint64_t> const_int;
  std::unordered_map<uint32_t, uint32_t> push_root_struct_ty;  // var_id -> struct_ty
  std::unordered_map<uint32_t, uint32_t> push_ptr_byte_off;    // ptr_id -> byte offset in PushConstants
  std::unordered_map<uint32_t, uint32_t> push_struct_val_ty;   // loaded struct val_id -> struct_ty
  std::unordered_map<uint32_t, uint64_t> u64_off;              // tracked u64 -> byte offset from expected base
  std::unordered_map<uint32_t, PtrTrack> psb_ptr;              // tracked PSB ptr -> (pointee_ty, byte_off)

  const uint32_t expected_byte_off = expected_member * 8u;
  bool saw_push_root = false;
  bool saw_valid_push_layout = false;
  bool saw_expected_member = false;
  bool saw_load = false;
  uint64_t max_end_byte = 0;

  auto get_member_off = [&](uint32_t sty, uint32_t m_idx, uint32_t& out_off) -> bool {
    auto it = member_offset_dec.find((uint64_t(sty) << 32) | m_idx);
    if (it != member_offset_dec.end()) { out_off = it->second; return true; }
    return false;
  };

  auto touches_tracked = [&](size_t start_op, uint32_t wc_in, size_t at_in) -> bool {
    for (uint32_t k = uint32_t(start_op); k < wc_in; ++k) {
      const uint32_t id = w[at_in + k];
      if (u64_off.count(id) || psb_ptr.count(id)) return true;
    }
    return false;
  };

  for (size_t at = 5; at < nwords;) {
    const uint32_t wc = w[at] >> 16;
    const uint32_t op = w[at] & 0xFFFFu;
    if (!wc || at + wc > nwords) return bail(1u);

    if (op == 71u && wc >= 4) {  // OpDecorate
      if (w[at + 2] == 6u) array_stride_dec[w[at + 1]] = w[at + 3];
    } else if (op == 72u && wc >= 5) {  // OpMemberDecorate
      if (w[at + 3] == 35u) {  // Offset
        member_offset_dec[(uint64_t(w[at + 1]) << 32) | w[at + 2]] = w[at + 4];
      }
    } else if (op == 21u && wc >= 4) {  // OpTypeInt
      TypeInfo ti;
      ti.kind = (w[at + 2] == 32u) ? 1u : (w[at + 2] == 64u) ? 2u : 3u;
      ti.size_bytes = w[at + 2] / 8u;
      types[w[at + 1]] = ti;
    } else if (op == 22u && wc >= 3) {  // OpTypeFloat
      TypeInfo ti;
      ti.kind = 3u;
      ti.size_bytes = w[at + 2] / 8u;
      types[w[at + 1]] = ti;
    } else if (op == 23u && wc >= 4) {  // OpTypeVector
      TypeInfo ti;
      ti.kind = 4u;
      ti.elem_ty = w[at + 2];
      ti.count = w[at + 3];
      auto eit = types.find(ti.elem_ty);
      ti.stride_bytes = (eit != types.end()) ? eit->second.size_bytes : 4u;
      ti.size_bytes = ti.stride_bytes * ti.count;
      types[w[at + 1]] = ti;
    } else if (op == 24u && wc >= 4) {  // OpTypeMatrix
      TypeInfo ti;
      ti.kind = 5u;
      ti.elem_ty = w[at + 2];
      ti.count = w[at + 3];
      auto eit = types.find(ti.elem_ty);
      ti.stride_bytes = (eit != types.end()) ? eit->second.size_bytes : 16u;
      ti.size_bytes = ti.stride_bytes * ti.count;
      types[w[at + 1]] = ti;
    } else if ((op == 28u || op == 29u) && wc >= 3) {  // OpTypeArray / OpTypeRuntimeArray
      TypeInfo ti;
      ti.kind = 6u;
      ti.elem_ty = w[at + 2];
      auto sit = array_stride_dec.find(w[at + 1]);
      auto eit = types.find(ti.elem_ty);
      ti.stride_bytes = (sit != array_stride_dec.end()) ? sit->second : ((eit != types.end()) ? eit->second.size_bytes : 0u);
      if (op == 28u && wc >= 4) {
        auto lit = const_int.find(w[at + 3]);
        if (lit != const_int.end() && lit->second <= 65536ull) {
          ti.count = uint32_t(lit->second);
          ti.size_bytes = uint32_t(std::min<uint64_t>(uint64_t(ti.stride_bytes) * ti.count, 1ull << 20));
        }
      }
      types[w[at + 1]] = ti;
    } else if (op == 30u && wc >= 2) {  // OpTypeStruct
      TypeInfo ti;
      ti.kind = 7u;
      uint32_t max_m = 0;
      for (uint32_t k = 2; k < wc; ++k) {
        const uint32_t mty = w[at + k];
        ti.members.push_back(mty);
        uint32_t moff = 0;
        if (get_member_off(w[at + 1], k - 2, moff)) {
          auto mit = types.find(mty);
          const uint32_t msz = (mit != types.end()) ? mit->second.size_bytes : 0u;
          if (moff + msz > max_m) max_m = moff + msz;
        }
      }
      ti.size_bytes = max_m;
      types[w[at + 1]] = ti;
    } else if (op == 32u && wc >= 4) {  // OpTypePointer
      TypeInfo ti;
      ti.kind = 8u;
      ti.storage_class = w[at + 2];
      ti.elem_ty = w[at + 3];
      ti.size_bytes = (ti.storage_class == 5349u) ? 8u : 0u;
      types[w[at + 1]] = ti;
    } else if (op == 43u && wc >= 4) {  // OpConstant
      auto tit = types.find(w[at + 1]);
      if (tit != types.end()) {
        if (tit->second.kind == 1u) {
          const_int[w[at + 2]] = uint64_t(w[at + 3]);
        } else if (tit->second.kind == 2u && wc >= 5) {
          const_int[w[at + 2]] = uint64_t(w[at + 3]) | (uint64_t(w[at + 4]) << 32);
        }
      }
    } else if (op == 46u && wc >= 3) {  // OpConstantNull
      auto tit = types.find(w[at + 1]);
      if (tit != types.end() && (tit->second.kind == 1u || tit->second.kind == 2u)) {
        const_int[w[at + 2]] = 0ull;
      }
    } else if (op == 59u && wc >= 4) {  // OpVariable
      if (w[at + 3] == 9u) {  // PushConstant
        uint32_t sty = 0;
        if (auto ptit = types.find(w[at + 1]); ptit != types.end() && ptit->second.kind == 8u) {
          sty = ptit->second.elem_ty;
        }
        push_root_struct_ty[w[at + 2]] = sty;
        saw_push_root = true;
        if (auto sit = types.find(sty); sit != types.end() && sit->second.kind == 7u && !sit->second.members.empty()) {
          bool all8 = true;
          for (uint32_t mty : sit->second.members) {
            auto mit = types.find(mty);
            if (mit == types.end() || mit->second.size_bytes != 8u) { all8 = false; break; }
          }
          if (all8) saw_valid_push_layout = true;
        }
      }
    } else if ((op == 113u || op == 114u) && wc >= 4) {  // OpUConvert / OpSConvert
      if (touches_tracked(3, wc, at)) return bail(4u);
      auto cit = const_int.find(w[at + 3]);
      if (cit != const_int.end()) const_int[w[at + 2]] = cit->second;
    } else if ((op == 65u || op == 66u || op == 67u || op == 70u) && wc >= 4) {  // AccessChain / PtrAccessChain
      const uint32_t res_id = w[at + 2];
      const uint32_t base_id = w[at + 3];
      const bool is_ptr_ac = (op == 67u || op == 70u);

      if (auto pr_it = push_root_struct_ty.find(base_id); pr_it != push_root_struct_ty.end()) {
        uint32_t k = is_ptr_ac ? 5u : 4u;
        if (k >= wc) return bail(3u);
        uint32_t cur_sty = pr_it->second;
        uint32_t total_off = 0;
        while (k < wc) {
          auto cit = const_int.find(w[at + k++]);
          if (cit == const_int.end()) return bail(3u);
          const uint32_t m_idx = uint32_t(cit->second);
          uint32_t moff = m_idx * 8u;
          if (cur_sty != 0u) {
            uint32_t dec_off = 0;
            if (get_member_off(cur_sty, m_idx, dec_off)) moff = dec_off;
            auto stit = types.find(cur_sty);
            if (stit != types.end() && stit->second.kind == 7u && m_idx < stit->second.members.size()) {
              cur_sty = stit->second.members[m_idx];
              if (auto ntit = types.find(cur_sty); ntit != types.end() && ntit->second.size_bytes == 8u) {
                saw_valid_push_layout = true;
              }
            } else {
              cur_sty = 0u;
            }
          }
          total_off += moff;
        }
        push_ptr_byte_off[res_id] = total_off;
      } else if (auto pit = psb_ptr.find(base_id); pit != psb_ptr.end()) {
        uint64_t off = pit->second.byte_off;
        uint32_t cur_ty = pit->second.pointee_ty;
        uint32_t k = 4u;
        if (is_ptr_ac) {
          if (k >= wc) return bail(3u);
          auto eit = const_int.find(w[at + k++]);
          if (eit == const_int.end() || eit->second > 4096ull) return bail(3u);
          auto ctit = types.find(cur_ty);
          const uint32_t elem_sz = (ctit != types.end() && ctit->second.size_bytes > 0) ? ctit->second.size_bytes : 0u;
          if (eit->second != 0ull && elem_sz == 0u) return bail(3u);
          off += eit->second * elem_sz;
        }
        while (k < wc) {
          auto iit = const_int.find(w[at + k++]);
          if (iit == const_int.end() || iit->second > 4096ull) return bail(3u);
          const uint32_t idx_val = uint32_t(iit->second);
          auto ctit = types.find(cur_ty);
          if (ctit == types.end()) return bail(3u);
          const auto& ti = ctit->second;
          if (ti.kind == 7u) {
            uint32_t moff = 0;
            if (idx_val >= ti.members.size() || !get_member_off(cur_ty, idx_val, moff)) return bail(3u);
            off += moff;
            cur_ty = ti.members[idx_val];
          } else if (ti.kind == 6u || ti.kind == 5u || ti.kind == 4u) {
            if (ti.stride_bytes == 0u) return bail(3u);
            off += uint64_t(idx_val) * ti.stride_bytes;
            cur_ty = ti.elem_ty;
          } else {
            return bail(3u);
          }
        }
        if (off > 4096ull) return bail(3u);
        psb_ptr[res_id] = {cur_ty, off};
      } else if (touches_tracked(3, wc, at)) {
        return bail(3u);
      }
    } else if (op == 61u && wc >= 4) {  // OpLoad
      const uint32_t res_ty = w[at + 1];
      const uint32_t res_id = w[at + 2];
      const uint32_t src_ptr = w[at + 3];
      if (auto pr_it = push_root_struct_ty.find(src_ptr); pr_it != push_root_struct_ty.end()) {
        push_struct_val_ty[res_id] = pr_it->second;
      } else if (auto pmit = push_ptr_byte_off.find(src_ptr); pmit != push_ptr_byte_off.end()) {
        if (pmit->second == expected_byte_off) {
          saw_expected_member = true;
          auto rtit = types.find(res_ty);
          if (rtit != types.end() && rtit->second.kind == 8u && rtit->second.storage_class == 5349u) {
            psb_ptr[res_id] = {rtit->second.elem_ty, 0ull};
          } else {
            u64_off[res_id] = 0ull;
          }
        }
      } else if (auto pit = psb_ptr.find(src_ptr); pit != psb_ptr.end()) {
        auto rtit = types.find(res_ty);
        if (rtit == types.end() || rtit->second.size_bytes == 0u) return bail(6u);
        const uint64_t end_b = pit->second.byte_off + rtit->second.size_bytes;
        if (end_b > 4096ull) return bail(6u);
        saw_load = true;
        if (end_b > max_end_byte) max_end_byte = end_b;
      } else if (touches_tracked(3, wc, at)) {
        return bail(6u);
      }
    } else if (op == 81u && wc >= 5) {  // OpCompositeExtract
      const uint32_t res_ty = w[at + 1];
      const uint32_t res_id = w[at + 2];
      const uint32_t src = w[at + 3];
      if (auto sv_it = push_struct_val_ty.find(src); sv_it != push_struct_val_ty.end()) {
        if (wc == 5) {
          const uint32_t m_idx = w[at + 4];
          uint32_t moff = m_idx * 8u;
          if (sv_it->second != 0u) {
            uint32_t dec_off = 0;
            if (get_member_off(sv_it->second, m_idx, dec_off)) moff = dec_off;
          }
          if (moff == expected_byte_off) {
            saw_expected_member = true;
            auto rtit = types.find(res_ty);
            if (rtit != types.end() && rtit->second.kind == 8u && rtit->second.storage_class == 5349u) {
              psb_ptr[res_id] = {rtit->second.elem_ty, 0ull};
            } else {
              u64_off[res_id] = 0ull;
            }
          }
        }
      } else if (touches_tracked(3, wc, at)) {
        return bail(4u);
      }
    } else if (op == 128u && wc >= 5) {  // OpIAdd
      const uint32_t res_id = w[at + 2];
      const uint32_t a = w[at + 3];
      const uint32_t b = w[at + 4];
      auto ua = u64_off.find(a);
      auto ub = u64_off.find(b);
      if (ua != u64_off.end() && ub != u64_off.end()) return bail(2u);
      if (ua != u64_off.end()) {
        auto cb = const_int.find(b);
        if (cb == const_int.end() || cb->second > 4096ull) return bail(2u);
        u64_off[res_id] = ua->second + cb->second;
      } else if (ub != u64_off.end()) {
        auto ca = const_int.find(a);
        if (ca == const_int.end() || ca->second > 4096ull) return bail(2u);
        u64_off[res_id] = ub->second + ca->second;
      } else if (psb_ptr.count(a) || psb_ptr.count(b)) {
        return bail(2u);
      }
    } else if ((op == 120u || op == 124u || op == 83u) && wc >= 4) {  // OpConvertUToPtr / OpBitcast / OpCopyObject
      const uint32_t res_ty = w[at + 1];
      const uint32_t res_id = w[at + 2];
      const uint32_t src = w[at + 3];
      auto rtit = types.find(res_ty);
      const bool is_psb_res = (rtit != types.end() && rtit->second.kind == 8u && rtit->second.storage_class == 5349u);
      if (auto uit = u64_off.find(src); uit != u64_off.end()) {
        if (is_psb_res) {
          psb_ptr[res_id] = {rtit->second.elem_ty, uit->second};
        } else if (op == 124u || op == 83u) {
          u64_off[res_id] = uit->second;
        } else {
          return bail(4u);
        }
      } else if (auto pit = psb_ptr.find(src); pit != psb_ptr.end()) {
        if (is_psb_res) {
          psb_ptr[res_id] = {rtit->second.elem_ty, pit->second.byte_off};
        } else {
          return bail(4u);
        }
      }
    } else if (op == 12u && wc > 5u) {  // OpExtInst
      if (touches_tracked(5u, wc, at)) return bail(4u);
    } else if (op >= 50u) {
      const size_t op_start = (op == 62u || op == 247u || op == 249u || op == 250u || op == 251u || op == 254u) ? 1u : 3u;
      if (wc > op_start && touches_tracked(op_start, wc, at)) return bail(4u);
    }

    at += wc;
  }

  if (!saw_push_root) return bail(1u);
  if (!saw_expected_member) return saw_valid_push_layout ? 64u : bail(7u);
  if (!saw_load) return bail(5u);
  const uint32_t aligned = (uint32_t(max_end_byte) + 63u) & ~63u;
  return uint16_t(std::clamp(aligned, 64u, 4096u));
}

inline std::set<uint32_t> ParseConsumedSpirvInputs(const std::vector<uint8_t>& code) {
  std::map<uint32_t, uint32_t> decorated;
  std::set<uint32_t> inputs, consumed;
  const auto* words = reinterpret_cast<const uint32_t*>(code.data());
  const size_t nwords = code.size() / 4;
  for (size_t at = 5; at < nwords;) {
    const uint32_t n = words[at] >> 16;
    const uint32_t op = words[at] & 65535u;
    if (!n || at + n > nwords) break;
    if (op == 71 && n >= 4 && words[at + 2] == 30) decorated[words[at + 1]] = words[at + 3];
    if (op == 59 && n >= 4 && words[at + 3] == 1) inputs.insert(words[at + 2]);
    at += n;
  }
  for (uint32_t id : inputs) {
    if (auto it = decorated.find(id); it != decorated.end()) consumed.insert(it->second);
  }
  return consumed;
}

inline bool HasSpirvDiscard(const std::vector<uint8_t>& code) {
  if (code.size() < 20) return false;
  const auto* words = reinterpret_cast<const uint32_t*>(code.data());
  if (words[0] != 0x07230203u) return false;
  const size_t nwords = code.size() / 4;
  for (size_t at = 5; at < nwords;) {
    const uint32_t n = words[at] >> 16;
    const uint32_t op = words[at] & 65535u;
    if (!n || at + n > nwords) break;
    if (op == 252u || op == 4416u || op == 5380u) return true;
    at += n;
  }
  return false;
}

inline bool IsSquareShadowSize(uint32_t w, uint32_t h) {
  return w == h && (w == 128u || w == 256u);
}

inline bool IsNpcShadowSize(uint32_t w, uint32_t h) {
  return w == 128u && h == 128u;
}

inline bool IsAuxBloomSize(uint32_t w, uint32_t h) {
  return (w == 320u && h == 180u) || (w == 160u && h == 90u) ||
         (w == 80u && h == 45u) || (w == 40u && h == 22u);
}


struct MetalPipelineObj {
  id<MTLRenderPipelineState> pso = nil;
  id<MTLDepthStencilState> dss = nil;
  MTLCullMode cull = MTLCullModeNone;
  MTLWinding front = MTLWindingCounterClockwise;
  float depth_bias = 0.0f;
  float depth_slope = 0.0f;
  bool depth_only = false;
  bool has_color = false;
  bool has_depth = false;
  bool depth_enable = false;
  bool depth_write = false;
  bool stencil_enable = false;
  bool blending_enabled = false;
  bool writes_color = false;
  bool has_discard = false;
  uint8_t depth_func = 0;
  uint16_t vs_const_bytes = 4096;
  uint16_t ps_const_bytes = 4096;
  uint32_t samples = 1;
};

struct SwizzleViews {
  struct Entry {
    uint32_t key = 0;
    id<MTLTexture> view = nil;
    MTLResourceID rid{};
  };
  std::vector<Entry> views;
  id<MTLTexture> GetWithId(__unsafe_unretained id<MTLTexture> base,
                                               MTLResourceID base_rid,
                                               const ComponentMapping& mapping,
                                               MTLResourceID& out_rid,
                                               bool* out_created = nullptr) {
    if (out_created) *out_created = false;
    if (mapping == kIdentityMapping) {
      out_rid = base_rid;
      return base;
    }
    uint32_t key = 0;
    for (unsigned i = 0; i < 4; ++i) key |= uint32_t(mapping[i]) << (i * 3);
    for (const auto& e : views) {
      if (e.key == key) {
        out_rid = e.rid;
        return e.view;
      }
    }
    const NSRange lvls = NSMakeRange(0, base.mipmapLevelCount);
    const NSRange slices = NSMakeRange(0, base.arrayLength);
    id<MTLTexture> view = [base newTextureViewWithPixelFormat:base.pixelFormat
                                                  textureType:base.textureType
                                                       levels:lvls
                                                       slices:slices
                                                      swizzle:MetalSwizzleChannels(mapping)];
    if (!view) {
      out_rid = base_rid;
      return base;
    }
    const MTLResourceID rid = view.gpuResourceID;
    __unsafe_unretained id<MTLTexture> raw_view = view;
    views.push_back({key, std::move(view), rid});
    if (out_created) *out_created = true;
    out_rid = rid;
    return raw_view;
  }
  void Clear() { views.clear(); }
};

struct SamplerKey {
  uint64_t w0 = 0, w1 = 0;
  bool operator==(const SamplerKey& o) const { return w0 == o.w0 && w1 == o.w1; }
};
struct SamplerKeyHash {
  size_t operator()(const SamplerKey& k) const {
    const uint64_t w[2]{k.w0, k.w1};
    return HashWords(w, 2);
  }
};
struct SamplerEntry {
  id<MTLSamplerState> state = nil;
  MTLResourceID rid{};
};

struct DssKey {
  std::array<uint32_t, 8> words{};
  bool operator==(const DssKey& o) const { return words == o.words; }
};
struct DssKeyHash {
  size_t operator()(const DssKey& k) const {
    uint64_t w[4];
    std::memcpy(w, k.words.data(), sizeof(w));
    return HashWords(w, 4);
  }
};

struct IosGpuScopeGuard {
  IosGpuScopeGuard() { naruto_ios_gpu_enter(); }
  ~IosGpuScopeGuard() { naruto_ios_gpu_leave(); }
  IosGpuScopeGuard(const IosGpuScopeGuard&) = delete;
  IosGpuScopeGuard& operator=(const IosGpuScopeGuard&) = delete;
};

struct ArgGroupKey {
  uint32_t count = 0;
  uint64_t words[2 + 3 * 20];  // max 20 registers: 2 masks + up to 20 2D + 20 Cube + 20 samplers
  bool operator==(const ArgGroupKey& o) const {
    return count == o.count && std::memcmp(words, o.words, count * sizeof(uint64_t)) == 0;
  }
};
struct ArgGroupKeyHash {
  size_t operator()(const ArgGroupKey& k) const { return HashWords(k.words, k.count); }
};

struct ArgGroupSlice {
  __unsafe_unretained id<MTLBuffer> buffer = nil;
  NSUInteger off0 = 0;
  NSUInteger off2 = 0;
  NSUInteger off3 = 0;
  bool has_cube = false;
};

struct RecordedDraw {
  const MetalPipelineObj* p = nullptr;
  MTLViewport vp{};
  MTLScissorRect sc{};
  std::array<float, 4> blend_factor{};
  uint32_t stencil_ref = 0;
  ArgGroupSlice arg_slice;
  uint64_t push_constants[3]{};
  uint32_t stream_count = 0;
  std::array<__unsafe_unretained id<MTLBuffer>, 8> streams{};
  std::array<NSUInteger, 8> stream_offsets{};
  std::array<NSUInteger, 8> stream_strides{};
  __unsafe_unretained id<MTLBuffer> idx_buf = nil;
  NSUInteger idx_off = 0;
  uint32_t index_count = 0;
  int32_t base_vertex = 0;
  uint8_t topology = 0;
  bool index32 = false;
};

struct EncoderImpTable {
  Class cls = Nil;
  bool ready = false;
  using SetObjFn   = void (*)(__unsafe_unretained id, SEL, __unsafe_unretained id);
  using SetCullFn  = void (*)(__unsafe_unretained id, SEL, MTLCullMode);
  using SetFrontFn = void (*)(__unsafe_unretained id, SEL, MTLWinding);
  using SetBiasFn  = void (*)(__unsafe_unretained id, SEL, float, float, float);
  using SetClipFn  = void (*)(__unsafe_unretained id, SEL, MTLDepthClipMode);
  using SetVpFn    = void (*)(__unsafe_unretained id, SEL, MTLViewport);
  using SetScFn    = void (*)(__unsafe_unretained id, SEL, MTLScissorRect);
  using SetBlendFn = void (*)(__unsafe_unretained id, SEL, float, float, float, float);
  using SetStenFn  = void (*)(__unsafe_unretained id, SEL, uint32_t);
  using SetBufFn   = void (*)(__unsafe_unretained id, SEL, __unsafe_unretained id, NSUInteger, NSUInteger);
  using SetOffFn   = void (*)(__unsafe_unretained id, SEL, NSUInteger, NSUInteger);
  using SetBytesFn = void (*)(__unsafe_unretained id, SEL, const void*, NSUInteger, NSUInteger);
  using SetBufStFn = void (*)(__unsafe_unretained id, SEL, __unsafe_unretained id, NSUInteger, NSUInteger, NSUInteger);
  using SetOffStFn = void (*)(__unsafe_unretained id, SEL, NSUInteger, NSUInteger, NSUInteger);
  using DrawIdxFn  = void (*)(__unsafe_unretained id, SEL, MTLPrimitiveType, NSUInteger, MTLIndexType,
                              __unsafe_unretained id, NSUInteger, NSUInteger, NSInteger, NSUInteger);
  SetObjFn   setPso = nullptr;
  SetObjFn   setDss = nullptr;
  SetCullFn  setCull = nullptr;
  SetFrontFn setFront = nullptr;
  SetBiasFn  setBias = nullptr;
  SetClipFn  setDepthClip = nullptr;
  SetVpFn    setVp = nullptr;
  SetScFn    setSc = nullptr;
  SetBlendFn setBlend = nullptr;
  SetStenFn  setSten = nullptr;
  SetBufFn   setVBuf = nullptr;
  SetOffFn   setVOff = nullptr;
  SetBufFn   setFBuf = nullptr;
  SetOffFn   setFOff = nullptr;
  SetBytesFn setVBytes = nullptr;
  SetBytesFn setFBytes = nullptr;
  SetBufStFn setVBufStride = nullptr;
  SetOffStFn setVOffStride = nullptr;
  DrawIdxFn  drawIdx = nullptr;

  void Bind(__unsafe_unretained id<MTLRenderCommandEncoder> enc) {
    Class c = object_getClass(enc);
    if (c == cls && ready) return;
    cls = c;
    ready = false;
    if (!c) return;
    const IMP fwd = reinterpret_cast<IMP>(&_objc_msgForward);
    auto grab = [&]<typename Fn>(SEL sel, Fn& dst) -> bool {
      if (![enc respondsToSelector:sel]) return false;
      IMP imp = class_getMethodImplementation(c, sel);
      if (!imp || imp == fwd) return false;
      dst = reinterpret_cast<Fn>(imp);
      return true;
    };
    ready =
        grab(@selector(setRenderPipelineState:), setPso) &&
        grab(@selector(setDepthStencilState:), setDss) &&
        grab(@selector(setCullMode:), setCull) &&
        grab(@selector(setFrontFacingWinding:), setFront) &&
        grab(@selector(setDepthBias:slopeScale:clamp:), setBias) &&
        grab(@selector(setDepthClipMode:), setDepthClip) &&
        grab(@selector(setViewport:), setVp) &&
        grab(@selector(setScissorRect:), setSc) &&
        grab(@selector(setBlendColorRed:green:blue:alpha:), setBlend) &&
        grab(@selector(setStencilReferenceValue:), setSten) &&
        grab(@selector(setVertexBuffer:offset:atIndex:), setVBuf) &&
        grab(@selector(setVertexBufferOffset:atIndex:), setVOff) &&
        grab(@selector(setFragmentBuffer:offset:atIndex:), setFBuf) &&
        grab(@selector(setFragmentBufferOffset:atIndex:), setFOff) &&
        grab(@selector(setVertexBytes:length:atIndex:), setVBytes) &&
        grab(@selector(setFragmentBytes:length:atIndex:), setFBytes) &&
        grab(@selector(setVertexBuffer:offset:attributeStride:atIndex:), setVBufStride) &&
        grab(@selector(setVertexBufferOffset:attributeStride:atIndex:), setVOffStride) &&
        grab(@selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:), drawIdx);
  }
};

// Monotonic completion tracker driven directly by MTLCommandBuffer completion handlers.
class MetalCompletion {
 public:
  explicit MetalCompletion(std::shared_ptr<FailureChannel> failures)
      : failures_(std::move(failures)) {}

  uint64_t Completed() const { return completed_.load(std::memory_order_acquire); }

  void OnSubmitted(uint64_t seq) {
    std::lock_guard lk(mtx_);
    in_flight_.push_back({seq, false});
    ++submissions_;
  }

  void OnCompleted(uint64_t seq, bool error, const std::string& err_msg) {
    std::vector<FrameEvent> to_signal;
    bool retain_fail = false;
    {
      std::lock_guard lk(mtx_);
      for (auto& e : in_flight_) {
        if (e.seq == seq) {
          e.done = true;
          break;
        }
      }
      uint64_t adv = completed_.load(std::memory_order_relaxed);
      while (!in_flight_.empty() && in_flight_.front().done) {
        adv = in_flight_.front().seq;
        in_flight_.pop_front();
        ++completed_count_;
      }
      if (adv > completed_.load(std::memory_order_relaxed)) {
        completed_.store(adv, std::memory_order_release);
      }
      if (error && !failed_) {
        failed_ = true;
        retain_fail = true;
      }
      auto it = events_.begin();
      while (it != events_.end()) {
        if (it->first <= adv || failed_) {
          to_signal.push_back(std::move(it->second));
          it = events_.erase(it);
        } else {
          ++it;
        }
      }
    }
    if (retain_fail && failures_) {
      failures_->Retain({seq, "metal-completion",
                         fmt::format("{{\"reason\":\"metal-command-buffer-error\",\"detail\":\"{}\"}}",
                                     JsonText(err_msg))});
    }
    for (auto& ev : to_signal) {
      SignalFrameEvent(ev);
      events_set_.fetch_add(1, std::memory_order_relaxed);
    }
    cv_.notify_all();
  }

  bool SetEventOnCompletion(uint64_t target, FrameEvent ev) {
    if (!ev) return false;
    bool immediate = false;
    {
      std::lock_guard lk(mtx_);
      if (completed_.load(std::memory_order_acquire) >= target || failed_ ||
          (failures_ && failures_->Failed())) {
        immediate = true;
      } else {
        events_.emplace_back(target, std::move(ev));
      }
    }
    if (immediate) {
      SignalFrameEvent(ev);
      events_set_.fetch_add(1, std::memory_order_relaxed);
    }
    return true;
  }

  bool WaitFor(uint64_t target, std::chrono::milliseconds budget) {
    if (completed_.load(std::memory_order_acquire) >= target) return true;
    std::unique_lock lk(mtx_);
    return cv_.wait_for(lk, budget, [&] {
      return completed_.load(std::memory_order_acquire) >= target;
    });
  }

  std::string Summary() const {
    std::lock_guard lk(mtx_);
    return fmt::format("\"submissions\":{},\"completed\":{},\"events_set\":{},\"failed\":{}",
                       submissions_, completed_count_, events_set_.load(std::memory_order_relaxed), failed_);
  }

 private:
  struct Pending {
    uint64_t seq = 0;
    bool done = false;
  };
  std::shared_ptr<FailureChannel> failures_;
  mutable std::mutex mtx_;
  std::condition_variable cv_;
  std::deque<Pending> in_flight_;
  std::vector<std::pair<uint64_t, FrameEvent>> events_;
  std::atomic<uint64_t> completed_{0};
  std::atomic<uint64_t> events_set_{0};
  uint64_t submissions_ = 0;
  uint64_t completed_count_ = 0;
  bool failed_ = false;
};

}  // namespace

class Backend final : public gpu::Backend {
 public:
  explicit Backend(std::shared_ptr<FailureChannel> failures);
  ~Backend() override;

  bool Initialize(std::string& evidence, const RenderMode& mode) override;
  std::string DeviceName() const override;
  bool Shutdown(std::string& evidence) override;
  bool InitializeFrontend(uint64_t session_generation, std::string& evidence) override;
  bool VerifyFrontend(uint64_t session_generation, std::string& evidence) override;
  bool ReleaseFrontend(uint64_t session_generation, std::string& evidence) override;
  bool CreateSurface(const SurfaceDesc& desc, std::string& evidence) override;
  bool DestroySurface(uint32_t key, std::string& evidence) override;
  bool EnsureSurface(const SurfaceDesc& desc, std::string& evidence) override;
  bool ClearSurfaces(const ClearRequest& request, uint64_t& fence, std::string& evidence) override;
  bool WaitIdle(std::string& evidence) override;
  bool WaitSubmitted(std::string& evidence) override;
  bool CloseFrame(FrameEvent event, uint64_t& target, std::string& evidence) override;
  bool AttachWindow(const platform::NativeWindow& window, std::string& evidence, const PresentMode& mode) override;
  bool DetachWindow(std::string& evidence) override;
  bool SetGammaRamp(const std::array<uint16_t, 768>& words, std::string& evidence) override;
  bool SetVsync(bool enabled, std::string& evidence) override;
  bool Reconfigure(const RenderMode& render, const PresentMode& present, std::string& evidence) override;
  bool StageFront(uint32_t key, uint32_t& slot, std::string& evidence) override;
  bool Present(uint32_t slot, bool capture, std::vector<uint8_t>& bgra, uint32_t& width, uint32_t& height,
               std::string& evidence, bool& presented) override;
  bool UploadUiTexture(uint32_t key, uint32_t width, uint32_t height, const std::vector<uint8_t>& rgba,
                       std::string& evidence) override;
  bool ReleaseUiTexture(uint32_t key, std::string& evidence) override;
  bool SetUiFrame(UiFrame frame, std::string& evidence) override;
  std::string ResourceCounts() override;
  bool ReleaseTexture(uint32_t key, std::string& evidence) override;
  bool ReleaseSampled(uint32_t address, std::string& evidence) override;
  bool LiveResources(ResourceKeys& keys, std::string& evidence) override;
  bool ResolveSurface(const ResolveRequest& request, uint64_t& fence, std::string& evidence) override;
  bool DrawIndexed(const DrawRequest& request, uint64_t& fence, std::string& evidence) override;
  std::string PipelineList() override;
  std::vector<PipelineDesc> PipelineDescs() override;
  bool PreparePipelines(std::string& evidence) override;
  bool PrecompilePipeline(const PipelineDesc& desc, bool& present, std::string& evidence) override;
  void PrefetchPipelines(const std::vector<DrawRequest>& batch) override;
  bool PostPipeline(const PipelineDesc& desc) override;
  std::string PipelineSummary() override;
  bool UploadSampled(const DrawTexture& texture, std::string& evidence) override;
  bool UploadBuffer(const BufferUpload& upload, std::string& evidence) override;
  bool ReleaseBuffer(uint64_t key, std::string& evidence) override;
  bool ReadTexture(uint32_t key, std::vector<uint8_t>& rgba, uint32_t& width, uint32_t& height,
                   std::string& evidence) override;
  bool ReadSampled(uint32_t key, uint32_t level, std::vector<uint8_t>& rows, TextureFormat& format,
                   uint32_t& width, uint32_t& height, uint32_t& row_bytes, std::string& evidence) override;
  bool ReadSurface(uint32_t key, uint64_t after_fence, std::vector<uint8_t>& rgba, uint32_t& width,
                   uint32_t& height, std::string& evidence) override;
#if defined(NATIVE_RENDERER_ENGINE_FAULT_TEST)
  bool SeedSampledForTest(uint32_t address, bool in_flight, std::string& evidence) override {
    (void)address; (void)in_flight; evidence = "{}"; return false;
  }
  bool ReadBufferForTest(uint64_t key, std::vector<uint8_t>& bytes, std::string& evidence) override {
    (void)key; bytes.clear(); evidence = "{}"; return false;
  }
  CompletionTestHooks* CompletionHooksForTest() override { return nullptr; }
#endif

 private:
  bool Wait(bool close, std::string& evidence);
  struct State;
  std::unique_ptr<State> state_;
};

struct Backend::State {
  gpu::InitializerServices frontend;
  std::shared_ptr<FailureChannel> failures;
  std::unique_ptr<MetalCompletion> completion;

  id<MTLDevice> device = nil;
  id<MTLCommandQueue> queue = nil;
  id<MTLLibrary> library = nil;
  id<MTLResidencySet> residency_set = nil;
  id<MTLHeap> rt_heap = nil;        // v23.17: Dedicated 48 MiB Private MTLHeap for RT pool & resolve targets
  bool has_residency_set = false;
  bool residency_dirty = false;
  int cached_eff_tier = 0;
  bool use_unretained_cb = true;
  bool use_private_tex = true;
  bool use_fp16_msaa_resolve = true;
  bool use_lock_60hz = true;        // v23.13: Fixed 60 Hz ProMotion CADisplayLink pin (no 48Hz/120Hz)
  bool use_lossless_tex = true;     // v23.17: Apple A19 Hardware Lossless AFBC (no PixelFormatView on same-fmt swizzle)
  bool use_rt_heap = true;          // v23.17: 48 MiB MTLHeapTypeAutomatic for 1x color RTs & resolve pool
  bool use_lazy_afbc = false;       // Legacy promotion OFF (use_lossless_tex handles AFBC natively without blits)
  bool use_imp_cache = true;
  bool use_tex_dedup = true;        // 64-bit content hash skips no-op texture re-uploads
  bool use_lazy_resolve = true;     // Lazy CoW aliasing for 1x color full-surface resolves
  bool use_swap_resolve = true;     // v23.12: Zero-Blit RT texture pool swap on full ClearSurfaces
  bool use_late_drawable = true;    // Commit 3D CB before nextDrawable() wait
  bool use_thermal_mip = true;      // Nearest mip filter on Thermal Fair/Serious
  bool use_upload_wc = true;        // WriteCombined CPU cache mode on write-only upload pages
  bool use_smart_const = true;      // Content-aware VS/PS/Shared constant dedup
  bool use_store_dontcare = true;   // Stencil/color MTLStoreActionDontCare
  bool use_deferred_pass = false;      // v23.16: Direct Metal streaming in 1x MSAA (zero rec_draws copy & zero GPU delay)
  bool use_inline_msaa_resolve = true; // v19: Inline TBDR hardware MSAA resolve inside E1 draw pass
  bool use_opaque_first = true;        // F1: Solid-before-foliage Early-Z sorting inside pass
  bool use_displaylink = false;     // v22.2: OFF by default (iOS 27 safe; opt-in via NARUTO_IOS_DISPLAYLINK=1)
  bool use_trim_const = true;       // v21 FINAL: Per-shader SPIR-V max_reg constant trimming
  bool use_cull_dead_draws = true;  // v21 FINAL: CPU cull colorMask=0 + no depth/stencil write
  int dl_latency_level = 1;
  uint32_t frame_draws_count = 0;
  int use_shadow_halfrate = 0;      // v20: Legacy global 30Hz shadow skip (OFF by default)
  bool use_shadow_rr = true;        // v23.17: Glitch-free Round-Robin NPC shadows (128x128 50%/frame, Hero 256x256 stays 60Hz)
  uint32_t frame_npc_shadow_idx = 0;
  bool skip_cur_npc_shadow = false;
  std::array<float, 4> last_npc_shadow_clear{1.0f, 1.0f, 1.0f, 1.0f};
  uint32_t rt_heap_allocs = 0;
  float shadow_rt_scale = 0.5f;     // v23.16: 0.5x char shadow RTs (128/64px exact POT, 4x lighter shadow passes; opt-in 1.0)
  float depth_bias_scale = 1.0f;    // v23.10: multiplier after D3D9->D32F 2^24 auto-scale
  float depth_slope_scale = 1.0f;   // v23.10: slope-scale bias multiplier
  float depth_bias_clamp = 0.0f;    // v23.10: optional Metal setDepthBias clamp
  int depth_clamp_mode = 0;         // v23.10: 0=Clip (Vulkan/D3D9 default), 1=Clamp depth_only, 2=Clamp biased, 3=Clamp all
  bool use_aux_rt_scale = true;     // v18/v23.18: bloom/blur pyramid RT scale
  float aux_rt_scale = 0.5f;        // v23.18: 0.5x bloom pyramid (4x lighter soft glow, 720p/UI untouched)
  bool use_distant_lod = true;      // v23.18: adaptive mipmap LOD floor on large world textures under load
  bool saw_shadow_draw_in_batch = false;
  float max_af_base = 4.0f;         // v23.0: 4x AF base (crisp on 6.3" OLED, lower TMU power to prevent A19 CLPC throttle)
  int gpu_load_tier = 0;            // v20: 0=cool, 1=sustained(ema>14.5ms), 2=hot(ema>17.0ms)
  uint64_t tier_up_since_ns = 0;
  uint64_t tier_down_since_ns = 0;
  bool diag_1x1_tex = false;
  bool diag_null_ps = false;
  bool diag_skip_draw = false;
  uint32_t midframe_kick_draws = 500;  // v23.12: pass-boundary GPU kick threshold
  uint32_t midpass_kick_draws = 1100;  // v23.18: 1x-MSAA mid-scene Konoha CB kick (kills CPU->GPU bubble!)
  uint32_t frame_kicks = 0;
  bool supports_bc = false;
  EncoderImpTable enc_imp;
  std::unordered_set<uint32_t> swizzled_tex_keys;
  std::unordered_set<uint32_t> swizzled_sampled_keys;
  std::unordered_set<uint64_t> logged_resolve_shapes;
  std::vector<uint8_t> bc_decode_scratch;

  // Persistent MTLBinaryArchive for compiled A19 GPU machine code (async E-core serialization)
  std::mutex archive_mtx;
  id<MTLBinaryArchive> binary_archive = nil;
  dispatch_queue_t archive_save_queue = nil;
  std::filesystem::path archive_path;
  std::atomic<uint64_t> archive_added{0};
  std::atomic<uint64_t> archive_saved{0};
  std::atomic<bool> archive_save_in_flight{false};
  std::set<std::pair<std::string, std::string>> vs_ps_pairs;
  size_t vs_ps_pairs_saved = 0;

  std::mutex dss_mtx;
  std::unordered_map<DssKey, id<MTLDepthStencilState>, DssKeyHash> dss_cache;
  std::unordered_map<SamplerKey, SamplerEntry, SamplerKeyHash> sampler_cache;
  bool has_last_sampler = false;
  SamplerKey last_sampler_key{};
  MTLResourceID last_sampler_rid{};
  id<MTLSamplerState> default_sampler = nil;
  id<MTLSamplerState> linear_clamp_sampler = nil;
  id<MTLTexture> fallback_tex[3]{nil, nil, nil};  // 2D, 3D, Cube
  MTLResourceID fallback_tex_id[3]{};
  MTLResourceID default_sampler_id{};
  std::array<MTLResourceID, 32> default_set0_ids{};
  std::array<MTLResourceID, 32> default_set1_ids{};
  std::array<MTLResourceID, 32> default_set2_ids{};
  std::array<MTLResourceID, 32> default_set3_ids{};
  id<MTLBuffer> static_fallback_arg_buf = nil;  // [0..255]:set1(3D), [256..511]:set2(Cube), [512..767]:set0(2D), [768..1023]:set3(Smp)

  uint64_t next_sequence = 1;
  uint64_t pending_sequence = 0;
  bool ready = false;
  bool operation_poisoned = false;
  bool unproved_execution = false;
  uint32_t owner_thread = 0;
  uint64_t epoch = 0;

  RenderMode render_mode;
  PresentMode present_mode;
  uint32_t eff_msaa_cap = 1;        // v23.0: Ironclad MSAA sample cap (default 1x -> guarantees samples=1 on all RTs!)
  std::atomic<uint32_t> pipeline_msaa{1};
  uint32_t PipelineSamples(uint32_t guest) const {
    const uint32_t cap = pipeline_msaa.load(std::memory_order_relaxed);
    return (guest > 1 && cap > 0) ? std::min(guest, cap) : guest;
  }

  // Upload page pool (MTLStorageModeShared, unified CPU+GPU memory)
  struct UploadPage {
    id<MTLBuffer> buffer = nil;
    uint8_t* mapped = nullptr;
    uint64_t gpu_address = 0;
    size_t size = 0;
    size_t used = 0;
  };

  struct Surface;
  struct Batch {
    uint64_t sequence = 0;
    id<MTLCommandBuffer> cmd_buf = nil;
    id<MTLCommandBuffer> pre_blit_cb = nil;
    id<MTLRenderCommandEncoder> render_enc = nil;
    id<MTLBlitCommandEncoder> blit_enc = nil;
    id<MTLBlitCommandEncoder> pre_blit_enc = nil;
    id<MTLSharedEvent> pre_event = nil;
    uint64_t pre_event_val = 0;
    std::vector<UploadPage> pages;
    std::vector<id> retained_objs;
    std::vector<std::shared_ptr<void>> retained_cpp;
    uint64_t operations = 0;
    uint32_t draws_in_batch = 0;

    // Active render pass state (direct or E1 deferred recording)
    bool cmd_buf_encoded = false;
    bool draw_pass_active = false;
    bool rec_active = false;
    bool rec_clear_c = false;
    bool rec_clear_d = false;
    bool rec_clear_s = false;
    std::array<float, 4> rec_clear_color{};
    float rec_clear_depth = 1.0f;
    uint8_t rec_clear_stencil = 0;
    bool pass_stencil_used = false;
    const void* draw_color_ptr = nullptr;
    const void* draw_depth_ptr = nullptr;
    Surface* draw_color_surf = nullptr;
    Surface* draw_depth_surf = nullptr;
    std::vector<RecordedDraw> rec_draws;
    std::vector<__unsafe_unretained id<MTLResource>> rec_resources;
    std::vector<uint32_t> rec_sampled_resolve_keys;
    std::unordered_set<const void*> used_resources;
    std::unordered_map<ArgGroupKey, ArgGroupSlice, ArgGroupKeyHash> arg_groups;
    bool has_last_arg = false;
    ArgGroupKey last_arg_key{};
    ArgGroupSlice last_arg_slice{};
    // Constant block reuse (16x256B chunk dirty tracking + exact SPIR-V max_reg trimming)
    std::array<uint64_t, 16> vs_uploaded_chunk_gen{}, ps_uploaded_chunk_gen{};
    uint16_t vs_uploaded_bytes = 0, ps_uploaded_bytes = 0;
    uint64_t vs_constants = 0, ps_constants = 0;
    std::array<uint8_t, 512> last_shared{};
    uint64_t last_shared_gpu = 0;

    // Redundant state filtering inside active render encoder
    bool bindings_valid = false;
    const void* bound_pso = nullptr;
    const void* bound_dss = nullptr;
    MTLCullMode bound_cull = MTLCullModeNone;
    MTLWinding bound_front = MTLWindingCounterClockwise;
    float bound_bias = 0.0f, bound_slope = 0.0f;
    MTLDepthClipMode bound_depth_clip = MTLDepthClipModeClip;
    MTLViewport bound_vp{};
    MTLScissorRect bound_scissor{};
    std::array<float, 4> bound_blend{};
    uint32_t bound_stencil = 0;
    const void* bound_vs_arg_buf = nullptr;
    NSUInteger bound_vs_off0 = NSUIntegerMax, bound_vs_off3 = NSUIntegerMax;
    const void* bound_vs_set2_buf = nullptr;
    NSUInteger bound_vs_set2_off = NSUIntegerMax;
    const void* bound_fs_arg_buf = nullptr;
    NSUInteger bound_fs_off0 = NSUIntegerMax, bound_fs_off3 = NSUIntegerMax;
    const void* bound_fs_set2_buf = nullptr;
    NSUInteger bound_fs_set2_off = NSUIntegerMax;
    bool bound_vs_push_valid = false;
    bool bound_fs_push_valid = false;
    uint64_t bound_vs_push[3]{};
    uint64_t bound_fs_push[3]{};
    uint32_t bound_stream_count = 0;
    std::array<const void*, 8> bound_streams{};
    std::array<NSUInteger, 8> bound_offsets{};
    std::array<NSUInteger, 8> bound_strides{};
  };

  bool batch_open = false;
  Batch batch;
  std::deque<Batch> batches_in_flight;
  std::vector<Batch> free_batches;
  std::vector<UploadPage> free_pages;
  MTLRenderPassDescriptor* rp_draw = nil;
  MTLRenderPassDescriptor* rp_aux = nil;
  uint64_t batches_closed = 0, upload_pages_created = 0;

  // Surfaces (Render targets & depth-stencil)
  struct Surface {
    SurfaceDesc desc;
    SurfaceDesc guest;
    id<MTLTexture> texture = nil;
    MTLResourceID gpu_id{};
    uint32_t tex_w = 0, tex_h = 0;
    float aux_scale = 1.0f;
    uint64_t last_use = 0;
    bool pending_clear_color = false;
    bool pending_clear_depth = false;
    bool pending_clear_stencil = false;
    bool has_stencil_data = false;
    bool stencil_is_zero_lazy = false;
    uint32_t alias_count = 0;
    uint8_t cow_misses = 0;
    std::array<float, 4> clear_color_val{};
    float clear_depth_val = 1.0f;
    uint8_t clear_stencil_val = 0;
    bool HasPendingClear() const {
      return pending_clear_color || pending_clear_depth || pending_clear_stencil;
    }
  };
  static constexpr uint32_t kTinyTarget = 16;
  static bool SkipHeals(const Surface& target) {
    return target.guest.width > kTinyTarget && target.guest.height > kTinyTarget;
  }
  std::unordered_map<uint32_t, Surface> surfaces;
  std::vector<Surface> retired_surfaces;

  // Resolve destination textures
  struct Texture {
    id<MTLTexture> texture = nil;
    id<MTLTexture> owned_texture = nil;
    MTLResourceID gpu_id{};
    MTLResourceID owned_gpu_id{};
    SwizzleViews views;
    uint32_t width = 0, height = 0;
    uint32_t tex_w = 0, tex_h = 0;
    uint32_t alias_surface_key = 0;
    bool depth = false, content_defined = false, render_target = false;
    bool has_pfv = true, owned_has_pfv = true, shared_owned = false;
    uint64_t last_use = 0;
  };
  std::unordered_map<uint32_t, Texture> textures;
  std::vector<Texture> retired_textures;
  struct FreeRtEntry {
    id<MTLTexture> texture = nil;
    MTLResourceID gpu_id{};
    uint32_t w = 0, h = 0;
    uint64_t last_use = 0;
  };
  std::vector<FreeRtEntry> free_rt_pool;
  size_t free_rt_pool_bytes = 0;
  static constexpr size_t kMaxRtPoolBytes = size_t(48) << 20;
  uint64_t textures_released = 0, textures_retired = 0;

  // Sampled textures (Hybrid: Static->Private, Dynamic->3-slot Shared Ring, ZERO pass breaks & ZERO per-frame allocs!)
  struct Sampled {
    struct RingSlot {
      id<MTLTexture> texture = nil;
      MTLResourceID gpu_id{};
      SwizzleViews views;
      uint64_t last_use = 0;
      bool has_pfv = true;
    };
    id<MTLTexture> texture = nil;
    MTLResourceID gpu_id{};
    SwizzleViews views;
    TextureFormat format = TextureFormat::kUnknown;
    uint32_t width = 0, height = 0, levels = 0;
    uint64_t layout = 0, version = 0, last_use = 0, content_hash = 0, written_seq = 0;
    bool cube = false;
    bool decoded_bc = false;
    bool is_dynamic = false;
    bool has_pfv = true;
    std::vector<RingSlot> ring;
  };
  std::unordered_map<uint32_t, Sampled> sampled;
  std::vector<Sampled> retired_sampled;
  uint64_t sampled_released = 0, sampled_retired = 0;

  // Vertex/Index buffers (UMA Shared 4-slot ring -> zero-copy CPU memcpy!)
  struct Buffer {
    struct RingSlot {
      id<MTLBuffer> buffer = nil;
      uint64_t last_use = 0;
    };
    id<MTLBuffer> buffer = nil;
    uint32_t bytes = 0;
    uint64_t version = 0, last_use = 0;
    std::vector<RingSlot> ring;
  };
  std::unordered_map<uint64_t, Buffer> buffers;
  std::vector<Buffer> retired_buffers;
  uint64_t buffers_created = 0, buffers_released = 0, buffers_retired = 0, buffer_uploads = 0;

  // Pipeline state & prefetch
  PipelineSet pipeline_set;
  std::map<std::string, uint32_t> vertex_locations;
  bool graphics_ready = false;
  std::unordered_map<uint64_t, PipelineSet::Pipeline> pipelines;
  uint64_t last_pso_key = 0;
  MetalPipelineObj* last_pso_ptr = nullptr;
  struct PrefetchedKey {
    uint64_t key = 0;
    uint32_t samples = 0;
    bool depth = false, color = false;
  };
  const DrawRequest* prefetched_batch = nullptr;
  std::vector<PrefetchedKey> prefetched_keys;
  size_t prefetched_next = 0;
  std::map<uint64_t, PipelineDesc> pipeline_descs;
  std::map<uint64_t, std::string> pipeline_origins;
  std::map<uint64_t, uint32_t> pipeline_worlds, pipeline_create_us;
  std::array<uint8_t, 4096> vs_block{}, ps_block{};
  std::array<uint64_t, 16> vs_chunk_gen{1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1},
                           ps_chunk_gen{1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1};

  // Built-in Metal pass pipelines (Resolve, Clear, Present, UI)
  id<MTLRenderPipelineState> pso_depth_resolve_ms = nil;
  id<MTLRenderPipelineState> pso_depth_resolve_single = nil;
  id<MTLRenderPipelineState> pso_sample_resolve = nil;
  id<MTLRenderPipelineState> pso_present = nil;
  id<MTLRenderPipelineState> pso_present_gamma = nil;
  id<MTLRenderPipelineState> pso_present_blit = nil;
  id<MTLRenderPipelineState> pso_ui = nil;
  std::unordered_map<uint32_t, id<MTLRenderPipelineState>> pso_clear_color;
  std::unordered_map<uint32_t, id<MTLRenderPipelineState>> pso_clear_depth;
  id<MTLDepthStencilState> dss_clear_depth = nil;
  id<MTLDepthStencilState> dss_clear_stencil = nil;
  id<MTLDepthStencilState> dss_clear_ds = nil;

  // Presentation & MetalFX
  platform::NativeWindow window;
  CAMetalLayer* metal_layer = nil;
  id display_link_host = nil;  // NarutoMetalDisplayLinkHost* (iOS 17+, opt-in)
  NarutoFixed60HzPin* fixed_60hz_pin = nil;  // v23.13: Fixed 60 Hz ProMotion pin
  static constexpr int pacing_target_hz = 60;
  double ema_gpu_ms = 0.0;
  uint32_t pace_frames = 0;
  uint32_t shadow_warm_frames = 0;
  bool shadow_seen_this_frame = false;
  bool Attached() const { return window.kind != platform::NativeWindow::Kind::kNone && metal_layer != nil; }
  uint32_t swap_w = 0, swap_h = 0;
  uint64_t staged_frames = 0, presents = 0;
  struct StageSlot {
    id<MTLTexture> texture = nil;
    id<MTLTexture> borrowed_tex = nil;
    uint32_t width = 0, height = 0;
    uint32_t source_key = 0;
    uint64_t last_use = 0;
    bool staged = false, presented = true;
    bool is_borrowed = false;
    bool source_is_surface = false;
  };
  std::array<StageSlot, 2> stages;
  bool has_borrowed_stage = false;
  void RefreshHasBorrowedStage() {
    has_borrowed_stage = (stages[0].staged && !stages[0].presented && stages[0].is_borrowed) ||
                         (stages[1].staged && !stages[1].presented && stages[1].is_borrowed);
  }
  std::array<uint16_t, 768> gamma{};
  std::array<uint32_t, 1024> cached_gamma_ramp{};
  id<MTLBuffer> gamma_ramp_buf = nil;
  bool gamma_ramp_dirty = true;
  bool gamma_is_identity = true;
  float cached_ramp_brightness = -1.0f;

  // Optional MetalFX Spatial Scaler
  id<MTLFXSpatialScaler> fx_scaler = nil;
  id<MTLTexture> fx_input = nil;
  id<MTLTexture> fx_output = nil;
  uint32_t fx_in_w = 0, fx_in_h = 0, fx_out_w = 0, fx_out_h = 0;

  // UI layer
  struct UiTexture {
    id<MTLTexture> texture = nil;
    uint32_t width = 0, height = 0;
    uint64_t last_use = 0;
  };
  std::unordered_map<uint32_t, UiTexture> ui_textures;
  std::vector<UiTexture> retired_ui_textures;
  id<MTLBuffer> ui_vbuf_ring[3]{nil, nil, nil};
  id<MTLBuffer> ui_ibuf_ring[3]{nil, nil, nil};
  uint32_t ui_ring_idx = 0;
  UiFrame ui_frame;
  uint64_t ui_texture_uploads = 0, ui_frames_drawn = 0, ui_draws_skipped = 0;
  bool UiFrameVisible() const {
    return ui_frame.width > 0 && ui_frame.height > 0 && !ui_frame.draws.empty() && !ui_frame.indices.empty();
  }

  // Telemetry & thermal governor 2.0 (linked with MetalFX + AF)
  uint64_t operations = 0, depth_resolves = 0;
  float thermal_aniso_cap = 16.0f;
  bool thermal_fx_suspended = false;
  uint64_t thermal_fx_cool_since_ns = 0;
  uint64_t prof_win_start_ns = 0;
  uint32_t prof_frames = 0, prof_rp = 0, prof_draws = 0, prof_resolves = 0, prof_clears = 0;
  uint32_t prof_tex_up = 0, prof_buf_up = 0, prof_kept_d = 0, prof_kept_c = 0;
  uint32_t prof_zc_stage = 0, prof_fp16_res = 0, prof_priv_tex = 0, prof_kicks = 0, prof_discard = 0;
  uint32_t prof_afbc_promote = 0, prof_vs_skip = 0, prof_ps_skip = 0, prof_sh_skip = 0;
  uint32_t prof_tex_dedup = 0, prof_lazy_res = 0, prof_swap_res = 0, prof_cow_mat = 0, prof_sh_half = 0, prof_sh_half_draws = 0;
  bool rp_audit_enabled = true, rp_audit_active = false, rp_audit_done = false;
  std::vector<std::string> rp_audit_log;
  uint32_t prof_pruned_d = 0, prof_pruned_c = 0, prof_reordered = 0, prof_inline_res = 0, prof_sten_skip = 0;
  uint32_t prof_dead_draws = 0, prof_miss16 = 0;
  uint64_t prof_const_bytes = 0, prof_hash_bytes = 0, last_present_ns = 0;
  std::vector<float> prof_frame_ms;
  std::atomic<uint64_t> prof_gpu_ns{0};
  std::atomic<uint64_t> frame_gpu_ns{0};
  double prev_cpu_s = 0.0;
  uint64_t last_pgo_flush_ns = 0;
  std::atomic<uint32_t> prof_pso_new{0};
  uint64_t total_draws = 0, total_passes = 0;

  bool InFlight(uint64_t last_use) const {
    return last_use > completion->Completed();
  }

  void TrackResidency(id<MTLResource> res) {
    if (!res || !has_residency_set || res.heap != nil) return;
    if (@available(iOS 18.0, *)) {
      [residency_set addAllocation:res];
      residency_dirty = true;
    }
  }

  void UntrackResidency(id<MTLResource> res) {
    if (!res || !has_residency_set || res.heap != nil) return;
    if (@available(iOS 18.0, *)) {
      [residency_set removeAllocation:res];
      residency_dirty = true;
    }
  }

  void ApplyLosslessCompression(MTLTextureDescriptor* d) const {
    if (!use_lossless_tex || d.storageMode != MTLStorageModePrivate) return;
    const MTLPixelFormat pf = d.pixelFormat;
    if (pf == MTLPixelFormatBC1_RGBA || pf == MTLPixelFormatBC3_RGBA || pf == MTLPixelFormatBC5_RGUnorm) return;
    if (@available(iOS 15.0, *)) {
      d.compressionType = MTLTextureCompressionTypeLossless;
    }
  }

  id<MTLTexture> AllocPrivateTexture(MTLTextureDescriptor* td, bool prefer_heap) {
    td.storageMode = MTLStorageModePrivate;
    ApplyLosslessCompression(td);
    if (prefer_heap && rt_heap) {
      td.hazardTrackingMode = MTLHazardTrackingModeTracked;
      id<MTLTexture> htex = [rt_heap newTextureWithDescriptor:td];
      if (htex) {
        ++rt_heap_allocs;
        return htex;  // rt_heap itself is already resident in residency_set
      }
      td.hazardTrackingMode = MTLHazardTrackingModeDefault;
    }
    id<MTLTexture> tex = [device newTextureWithDescriptor:td];
    if (tex) TrackResidency(tex);
    return tex;
  }

  void UntrackSwizzleViews(const SwizzleViews& sv) {
    for (const auto& e : sv.views) UntrackResidency(e.view);
  }

  void UntrackOwnedTextureIfUnused(id<MTLTexture> tex, const Texture* ignore = nullptr) {
    if (!tex || !has_residency_set || tex.heap != nil) return;
    for (const auto& [_, t] : textures) {
      if (&t == ignore) continue;
      if (t.owned_texture == tex || t.texture == tex) return;
    }
    for (const auto& rt : retired_textures) {
      if (&rt == ignore) continue;
      if (rt.owned_texture == tex || rt.texture == tex) return;
    }
    for (const auto& e : free_rt_pool) {
      if (e.texture == tex) return;
    }
    UntrackResidency(tex);
  }

  void CommitResidency() {
    if (!residency_dirty || !has_residency_set) return;
    if (@available(iOS 18.0, *)) {
      [residency_set commit];
      residency_dirty = false;
    }
  }

  void EndBlitEncoder() {
    if (batch.blit_enc) {
      [batch.blit_enc endEncoding];
      batch.blit_enc = nil;
    }
  }

  bool IsDrawPassActive() const { return batch.draw_pass_active || batch.rec_active; }

  bool ShouldSkipShadowThisFrame() const {
    if (use_shadow_halfrate <= 0 || shadow_warm_frames < 2u || ((presents & 1u) == 0u)) return false;
    return (use_shadow_halfrate >= 2) || (naruto_ios_get_thermal_state() >= 1);
  }

  void ResetBoundState() {
    batch.bindings_valid = false;
    batch.bound_vs_arg_buf = nullptr;
    batch.bound_vs_off0 = batch.bound_vs_off3 = NSUIntegerMax;
    batch.bound_vs_set2_buf = nullptr;
    batch.bound_vs_set2_off = NSUIntegerMax;
    batch.bound_fs_arg_buf = nullptr;
    batch.bound_fs_off0 = batch.bound_fs_off3 = NSUIntegerMax;
    batch.bound_fs_set2_buf = nullptr;
    batch.bound_fs_set2_off = NSUIntegerMax;
    batch.bound_vs_push_valid = false;
    batch.bound_fs_push_valid = false;
    batch.bound_stream_count = 0;
    if (!batch.used_resources.empty()) batch.used_resources.clear();
  }

  inline void AddRecResource(__unsafe_unretained id<MTLResource> res) {
    if (!res) return;
    const size_t n = batch.rec_resources.size();
    if (n <= 16u && batch.used_resources.empty()) {
      for (size_t i = 0; i < n; ++i) {
        if (batch.rec_resources[i] == res) return;
      }
      if (n == 16u) {
        for (size_t i = 0; i < n; ++i) batch.used_resources.insert((__bridge const void*)batch.rec_resources[i]);
        batch.used_resources.insert((__bridge const void*)res);
      }
      batch.rec_resources.push_back(res);
      return;
    }
    if (batch.used_resources.insert((__bridge const void*)res).second) {
      batch.rec_resources.push_back(res);
    }
  }

  void EncodeOneDraw(__unsafe_unretained id<MTLRenderCommandEncoder> enc, const RecordedDraw& d, bool use_imp) {
    auto& b = batch;
    const bool valid = b.bindings_valid;
    const auto& imp = enc_imp;
    const MetalPipelineObj* p = d.p;
    const void* pso_ptr = (__bridge const void*)p->pso;
    const void* dss_ptr = (__bridge const void*)p->dss;
    if (!valid || b.bound_pso != pso_ptr) {
      if (use_imp) imp.setPso(enc, @selector(setRenderPipelineState:), p->pso);
      else [enc setRenderPipelineState:p->pso];
      b.bound_pso = pso_ptr;
    }
    if (!valid || b.bound_dss != dss_ptr) {
      if (use_imp) imp.setDss(enc, @selector(setDepthStencilState:), p->dss);
      else [enc setDepthStencilState:p->dss];
      b.bound_dss = dss_ptr;
    }
    if (!valid || b.bound_cull != p->cull) {
      if (use_imp) imp.setCull(enc, @selector(setCullMode:), p->cull);
      else [enc setCullMode:p->cull];
      b.bound_cull = p->cull;
    }
    if (!valid || b.bound_front != p->front) {
      if (use_imp) imp.setFront(enc, @selector(setFrontFacingWinding:), p->front);
      else [enc setFrontFacingWinding:p->front];
      b.bound_front = p->front;
    }
    if (!valid || b.bound_bias != p->depth_bias || b.bound_slope != p->depth_slope) {
      if (use_imp) imp.setBias(enc, @selector(setDepthBias:slopeScale:clamp:), p->depth_bias, p->depth_slope, depth_bias_clamp);
      else [enc setDepthBias:p->depth_bias slopeScale:p->depth_slope clamp:depth_bias_clamp];
      b.bound_bias = p->depth_bias;
      b.bound_slope = p->depth_slope;
    }
    const MTLDepthClipMode want_clip = (depth_clamp_mode >= 3 ||
        (depth_clamp_mode == 2 && (p->depth_only || p->depth_bias != 0.0f || p->depth_slope != 0.0f)) ||
        (depth_clamp_mode == 1 && p->depth_only))
        ? MTLDepthClipModeClamp : MTLDepthClipModeClip;
    if (!valid || b.bound_depth_clip != want_clip) {
      if (use_imp) imp.setDepthClip(enc, @selector(setDepthClipMode:), want_clip);
      else [enc setDepthClipMode:want_clip];
      b.bound_depth_clip = want_clip;
    }
    if (!valid || std::memcmp(&d.vp, &b.bound_vp, sizeof(d.vp)) != 0) {
      if (use_imp) imp.setVp(enc, @selector(setViewport:), d.vp);
      else [enc setViewport:d.vp];
      b.bound_vp = d.vp;
    }
    if (!valid || std::memcmp(&d.sc, &b.bound_scissor, sizeof(d.sc)) != 0) {
      if (use_imp) imp.setSc(enc, @selector(setScissorRect:), d.sc);
      else [enc setScissorRect:d.sc];
      b.bound_scissor = d.sc;
    }
    if (!valid || d.blend_factor != b.bound_blend) {
      if (use_imp) imp.setBlend(enc, @selector(setBlendColorRed:green:blue:alpha:),
                                d.blend_factor[0], d.blend_factor[1], d.blend_factor[2], d.blend_factor[3]);
      else [enc setBlendColorRed:d.blend_factor[0] green:d.blend_factor[1]
                            blue:d.blend_factor[2] alpha:d.blend_factor[3]];
      b.bound_blend = d.blend_factor;
    }
    if (!valid || d.stencil_ref != b.bound_stencil) {
      if (use_imp) imp.setSten(enc, @selector(setStencilReferenceValue:), d.stencil_ref);
      else [enc setStencilReferenceValue:d.stencil_ref];
      b.bound_stencil = d.stencil_ref;
    }

    const auto& arg_slice = d.arg_slice;
    const void* abuf_ptr = (__bridge const void*)arg_slice.buffer;
    __unsafe_unretained id<MTLBuffer> set2_buf = arg_slice.has_cube ? arg_slice.buffer : static_fallback_arg_buf;
    const void* set2_ptr = (__bridge const void*)set2_buf;
    const NSUInteger set2_off = arg_slice.has_cube ? arg_slice.off2 : 256u;

    const bool vs_same = valid && (b.bound_vs_arg_buf == abuf_ptr);
    if (!vs_same) {
      if (use_imp) {
        imp.setVBuf(enc, @selector(setVertexBuffer:offset:atIndex:), arg_slice.buffer, arg_slice.off0, 0);
        imp.setVBuf(enc, @selector(setVertexBuffer:offset:atIndex:), arg_slice.buffer, arg_slice.off3, 3);
      } else {
        [enc setVertexBuffer:arg_slice.buffer offset:arg_slice.off0 atIndex:0];
        [enc setVertexBuffer:arg_slice.buffer offset:arg_slice.off3 atIndex:3];
      }
      b.bound_vs_arg_buf = abuf_ptr;
      b.bound_vs_off0 = arg_slice.off0;
      b.bound_vs_off3 = arg_slice.off3;
    } else {
      if (b.bound_vs_off0 != arg_slice.off0) {
        if (use_imp) imp.setVOff(enc, @selector(setVertexBufferOffset:atIndex:), arg_slice.off0, 0);
        else [enc setVertexBufferOffset:arg_slice.off0 atIndex:0];
        b.bound_vs_off0 = arg_slice.off0;
      }
      if (b.bound_vs_off3 != arg_slice.off3) {
        if (use_imp) imp.setVOff(enc, @selector(setVertexBufferOffset:atIndex:), arg_slice.off3, 3);
        else [enc setVertexBufferOffset:arg_slice.off3 atIndex:3];
        b.bound_vs_off3 = arg_slice.off3;
      }
    }
    if (!valid || b.bound_vs_set2_buf != set2_ptr) {
      if (use_imp) imp.setVBuf(enc, @selector(setVertexBuffer:offset:atIndex:), set2_buf, set2_off, 2);
      else [enc setVertexBuffer:set2_buf offset:set2_off atIndex:2];
      b.bound_vs_set2_buf = set2_ptr;
      b.bound_vs_set2_off = set2_off;
    } else if (b.bound_vs_set2_off != set2_off) {
      if (use_imp) imp.setVOff(enc, @selector(setVertexBufferOffset:atIndex:), set2_off, 2);
      else [enc setVertexBufferOffset:set2_off atIndex:2];
      b.bound_vs_set2_off = set2_off;
    }

    if (!p->depth_only) {
      const bool fs_same = valid && (b.bound_fs_arg_buf == abuf_ptr);
      if (!fs_same) {
        if (use_imp) {
          imp.setFBuf(enc, @selector(setFragmentBuffer:offset:atIndex:), arg_slice.buffer, arg_slice.off0, 0);
          imp.setFBuf(enc, @selector(setFragmentBuffer:offset:atIndex:), arg_slice.buffer, arg_slice.off3, 3);
        } else {
          [enc setFragmentBuffer:arg_slice.buffer offset:arg_slice.off0 atIndex:0];
          [enc setFragmentBuffer:arg_slice.buffer offset:arg_slice.off3 atIndex:3];
        }
        b.bound_fs_arg_buf = abuf_ptr;
        b.bound_fs_off0 = arg_slice.off0;
        b.bound_fs_off3 = arg_slice.off3;
      } else {
        if (b.bound_fs_off0 != arg_slice.off0) {
          if (use_imp) imp.setFOff(enc, @selector(setFragmentBufferOffset:atIndex:), arg_slice.off0, 0);
          else [enc setFragmentBufferOffset:arg_slice.off0 atIndex:0];
          b.bound_fs_off0 = arg_slice.off0;
        }
        if (b.bound_fs_off3 != arg_slice.off3) {
          if (use_imp) imp.setFOff(enc, @selector(setFragmentBufferOffset:atIndex:), arg_slice.off3, 3);
          else [enc setFragmentBufferOffset:arg_slice.off3 atIndex:3];
          b.bound_fs_off3 = arg_slice.off3;
        }
      }
      if (!valid || b.bound_fs_set2_buf != set2_ptr) {
        if (use_imp) imp.setFBuf(enc, @selector(setFragmentBuffer:offset:atIndex:), set2_buf, set2_off, 2);
        else [enc setFragmentBuffer:set2_buf offset:set2_off atIndex:2];
        b.bound_fs_set2_buf = set2_ptr;
        b.bound_fs_set2_off = set2_off;
      } else if (b.bound_fs_set2_off != set2_off) {
        if (use_imp) imp.setFOff(enc, @selector(setFragmentBufferOffset:atIndex:), set2_off, 2);
        else [enc setFragmentBufferOffset:set2_off atIndex:2];
        b.bound_fs_set2_off = set2_off;
      }
    }

    if (!b.bound_vs_push_valid ||
        b.bound_vs_push[0] != d.push_constants[0] ||
        b.bound_vs_push[1] != d.push_constants[1] ||
        b.bound_vs_push[2] != d.push_constants[2]) {
      if (use_imp) imp.setVBytes(enc, @selector(setVertexBytes:length:atIndex:), d.push_constants, 24, 4);
      else [enc setVertexBytes:d.push_constants length:24 atIndex:4];
      b.bound_vs_push[0] = d.push_constants[0];
      b.bound_vs_push[1] = d.push_constants[1];
      b.bound_vs_push[2] = d.push_constants[2];
      b.bound_vs_push_valid = true;
    }
    if (!p->depth_only) {
      if (!b.bound_fs_push_valid ||
          b.bound_fs_push[0] != d.push_constants[0] ||
          b.bound_fs_push[1] != d.push_constants[1] ||
          b.bound_fs_push[2] != d.push_constants[2]) {
        if (use_imp) imp.setFBytes(enc, @selector(setFragmentBytes:length:atIndex:), d.push_constants, 24, 4);
        else [enc setFragmentBytes:d.push_constants length:24 atIndex:4];
        b.bound_fs_push[0] = d.push_constants[0];
        b.bound_fs_push[1] = d.push_constants[1];
        b.bound_fs_push[2] = d.push_constants[2];
        b.bound_fs_push_valid = true;
      }
    }

    for (uint32_t i = 0; i < d.stream_count; ++i) {
      const void* sp = (__bridge const void*)d.streams[i];
      if (!valid || i >= b.bound_stream_count || b.bound_streams[i] != sp) {
        if (use_imp) imp.setVBufStride(enc, @selector(setVertexBuffer:offset:attributeStride:atIndex:),
                                       d.streams[i], d.stream_offsets[i], d.stream_strides[i], 8u + i);
        else [enc setVertexBuffer:d.streams[i] offset:d.stream_offsets[i]
                  attributeStride:d.stream_strides[i] atIndex:(8u + i)];
        b.bound_streams[i] = sp;
        b.bound_offsets[i] = d.stream_offsets[i];
        b.bound_strides[i] = d.stream_strides[i];
      } else if (b.bound_offsets[i] != d.stream_offsets[i] || b.bound_strides[i] != d.stream_strides[i]) {
        if (use_imp) imp.setVOffStride(enc, @selector(setVertexBufferOffset:attributeStride:atIndex:),
                                       d.stream_offsets[i], d.stream_strides[i], 8u + i);
        else [enc setVertexBufferOffset:d.stream_offsets[i]
                        attributeStride:d.stream_strides[i] atIndex:(8u + i)];
        b.bound_offsets[i] = d.stream_offsets[i];
        b.bound_strides[i] = d.stream_strides[i];
      }
    }
    if (d.stream_count > b.bound_stream_count) {
      b.bound_stream_count = d.stream_count;
    }

    if (!diag_skip_draw) {
      const MTLPrimitiveType prim = (d.topology == 1u) ? MTLPrimitiveTypeTriangleStrip : MTLPrimitiveTypeTriangle;
      const MTLIndexType itype = d.index32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
      if (use_imp) {
        imp.drawIdx(enc, @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:),
                    prim, d.index_count, itype, d.idx_buf, d.idx_off, 1, NSInteger(d.base_vertex), 0);
      } else {
        [enc drawIndexedPrimitives:prim
                        indexCount:d.index_count
                         indexType:itype
                       indexBuffer:d.idx_buf
                 indexBufferOffset:d.idx_off
                     instanceCount:1
                        baseVertex:d.base_vertex
                      baseInstance:0];
      }
    }
    b.bindings_valid = true;
  }

  // E1 + F1 + v19 Inline TBDR MSAA Resolve + Lazy Zero-Stencil Load/Store Elimination
  void FlushRecordedPass(bool discard_color, bool discard_depth, bool discard_stencil,
                         __unsafe_unretained id<MTLTexture> resolve_tex = nil) {
    if (!batch.rec_active) return;
    Surface* rec_color = batch.draw_color_surf;
    Surface* rec_depth = batch.draw_depth_surf;
    const bool clear_c = batch.rec_clear_c;
    const bool clear_d = batch.rec_clear_d;
    const bool clear_s = batch.rec_clear_s;
    const auto clear_col_val = batch.rec_clear_color;
    const float clear_d_val = batch.rec_clear_depth;
    const uint8_t clear_s_val = batch.rec_clear_stencil;

    batch.rec_active = false;
    batch.rec_clear_c = batch.rec_clear_d = batch.rec_clear_s = false;
    batch.draw_color_ptr = nullptr;
    batch.draw_depth_ptr = nullptr;
    batch.draw_color_surf = nullptr;
    batch.draw_depth_surf = nullptr;
    batch.pass_stencil_used = false;
    batch.rec_sampled_resolve_keys.clear();

    if (batch.rec_draws.empty() && !clear_c && !clear_d && !clear_s && !resolve_tex) {
      batch.rec_resources.clear();
      if (!batch.used_resources.empty()) batch.used_resources.clear();
      return;
    }

    bool any_pso_depth = false;
    bool any_pso_color = false;
    bool any_draw_stencil = false;
    for (const auto& d : batch.rec_draws) {
      if (d.p->has_depth) any_pso_depth = true;
      if (d.p->has_color) any_pso_color = true;
      if (d.p->stencil_enable) any_draw_stencil = true;
    }

    Surface* eff_color = rec_color;
    Surface* eff_depth = rec_depth;
    if (eff_depth && !any_pso_depth && !clear_d && !clear_s) {
      eff_depth = nullptr;
      ++prof_pruned_d;
    }
    if (eff_color && !any_pso_color && !clear_c && !resolve_tex) {
      eff_color = nullptr;
      ++prof_pruned_c;
    }
    if (!eff_color && !eff_depth) {
      batch.rec_draws.clear();
      batch.rec_resources.clear();
      if (!batch.used_resources.empty()) batch.used_resources.clear();
      return;
    }

    // v19 Lazy Zero-Stencil Load/Store Elimination:
    // If no draw in this pass uses stencil and stencil is either untouched or lazily cleared to 0,
    // skip BOTH stencil load AND stencil store (~3.7MB/pass saved on 720p 4x MSAA)!
    bool eff_clear_s = clear_s;
    uint8_t eff_clear_s_val = clear_s_val;
    bool stencil_skip_io = false;
    if (eff_depth) {
      if (any_draw_stencil) {
        if (!eff_clear_s && eff_depth->stencil_is_zero_lazy) {
          eff_clear_s = true;
          eff_clear_s_val = 0;
        }
        eff_depth->stencil_is_zero_lazy = false;
        eff_depth->has_stencil_data = true;
      } else {
        if (eff_clear_s && eff_clear_s_val == 0 && use_store_dontcare) {
          eff_depth->stencil_is_zero_lazy = true;
          eff_depth->has_stencil_data = false;
          eff_clear_s = false;
          stencil_skip_io = true;
          ++prof_sten_skip;
        } else if (eff_clear_s) {
          eff_depth->stencil_is_zero_lazy = false;
          eff_depth->has_stencil_data = true;
        } else if (!eff_depth->has_stencil_data && use_store_dontcare) {
          stencil_skip_io = true;
          ++prof_sten_skip;
        }
      }
    }

    const bool dc = use_store_dontcare && discard_color;
    const bool dd = use_store_dontcare && discard_depth;
    const bool ds = use_store_dontcare && (discard_stencil || stencil_skip_io);

    if ((!eff_color || (dc && !resolve_tex)) && (!eff_depth || (dd && ds))) {
      ++prof_discard;
      batch.rec_draws.clear();
      batch.rec_resources.clear();
      if (!batch.used_resources.empty()) batch.used_resources.clear();
      return;
    }

    if (use_opaque_first && eff_depth != nullptr && batch.rec_draws.size() >= 2) {
      auto z_dir = [](const RecordedDraw& d) -> int {
        if (!d.p || d.p->blending_enabled || !d.p->writes_color || d.p->stencil_enable ||
            !d.p->depth_enable || !d.p->depth_write || d.p->depth_bias != 0.0f || d.p->depth_slope != 0.0f) {
          return 0;
        }
        if (d.p->depth_func == 1u || d.p->depth_func == 3u) return 1;   // Less / LessEqual
        if (d.p->depth_func == 4u || d.p->depth_func == 6u) return -1;  // Greater / GreaterEqual (Reversed-Z)
        return 0;
      };
      const size_t n = batch.rec_draws.size();
      size_t i = 0;
      while (i < n) {
        const int dir = z_dir(batch.rec_draws[i]);
        if (dir == 0) { ++i; continue; }
        size_t j = i + 1;
        bool saw_discard = batch.rec_draws[i].p->has_discard;
        bool needs_sort = false;
        while (j < n && z_dir(batch.rec_draws[j]) == dir) {
          if (batch.rec_draws[j].p->has_discard) {
            saw_discard = true;
          } else if (saw_discard) {
            needs_sort = true;
          }
          ++j;
        }
        if (needs_sort) {
          std::stable_partition(batch.rec_draws.begin() + i, batch.rec_draws.begin() + j,
                                [](const RecordedDraw& d) { return !d.p->has_discard; });
          prof_reordered += uint32_t(j - i);
        }
        i = j;
      }
    }

    @autoreleasepool {
      if (!rp_draw) rp_draw = [MTLRenderPassDescriptor renderPassDescriptor];
      MTLRenderPassDescriptor* rp = rp_draw;
      if (eff_color) {
        rp.colorAttachments[0].texture = eff_color->texture;
        rp.colorAttachments[0].resolveTexture = resolve_tex;
        rp.colorAttachments[0].loadAction = clear_c ? MTLLoadActionClear : MTLLoadActionLoad;
        if (resolve_tex) {
          rp.colorAttachments[0].storeAction = dc ? MTLStoreActionMultisampleResolve : MTLStoreActionStoreAndMultisampleResolve;
        } else {
          rp.colorAttachments[0].storeAction = dc ? MTLStoreActionDontCare : MTLStoreActionStore;
        }
        if (dc) ++prof_discard;
        if (clear_c) {
          rp.colorAttachments[0].clearColor = MTLClearColorMake(
              clear_col_val[0], clear_col_val[1], clear_col_val[2], clear_col_val[3]);
        }
      } else {
        rp.colorAttachments[0].texture = nil;
        rp.colorAttachments[0].resolveTexture = nil;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
      }
      if (eff_depth) {
        rp.depthAttachment.texture = eff_depth->texture;
        rp.depthAttachment.loadAction = clear_d ? MTLLoadActionClear : MTLLoadActionLoad;
        rp.depthAttachment.storeAction = dd ? MTLStoreActionDontCare : MTLStoreActionStore;
        if (clear_d) rp.depthAttachment.clearDepth = clear_d_val;
        rp.stencilAttachment.texture = eff_depth->texture;
        rp.stencilAttachment.loadAction = eff_clear_s ? MTLLoadActionClear
                                        : (stencil_skip_io ? MTLLoadActionDontCare : MTLLoadActionLoad);
        rp.stencilAttachment.storeAction = ds ? MTLStoreActionDontCare : MTLStoreActionStore;
        if (eff_clear_s) rp.stencilAttachment.clearStencil = eff_clear_s_val;
        if (dd || ds) ++prof_discard;
      } else {
        rp.depthAttachment.texture = nil;
        rp.depthAttachment.loadAction = MTLLoadActionDontCare;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        rp.stencilAttachment.texture = nil;
        rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
        rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
      }

      EndBlitEncoder();
      id<MTLRenderCommandEncoder> enc = [batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
      if (!enc) {
        batch.rec_draws.clear();
        batch.rec_resources.clear();
        if (!batch.used_resources.empty()) batch.used_resources.clear();
        return;
      }
      const bool use_rset = has_residency_set;
      if (!use_rset) {
        AddRecResource(static_fallback_arg_buf);
        for (unsigned fi = 0; fi < 3; ++fi) AddRecResource(fallback_tex[fi]);
        for (const auto& up : batch.pages) AddRecResource(up.buffer);
      }
      batch.cmd_buf_encoded = true;
      batch.render_enc = enc;
      ResetBoundState();
      [enc setVertexBuffer:static_fallback_arg_buf offset:0 atIndex:1];
      [enc setFragmentBuffer:static_fallback_arg_buf offset:0 atIndex:1];
      if (use_imp_cache) enc_imp.Bind(enc);
      ++prof_rp;
      ++total_passes;

      if (__builtin_expect(rp_audit_active, 0) && rp_audit_log.size() < 160u) {
        const uint32_t aw = eff_color ? eff_color->desc.width : (eff_depth ? eff_depth->desc.width : 0u);
        const uint32_t ah = eff_color ? eff_color->desc.height : (eff_depth ? eff_depth->desc.height : 0u);
        rp_audit_log.push_back(fmt::format("RP({}x{},c={}d={},clr={}{},n={})",
            aw, ah, eff_color ? 1 : 0, eff_depth ? 1 : 0, clear_c ? "C" : "", clear_d ? "D" : "", batch.rec_draws.size()));
      }
      // v23.15 Batched Hybrid ResidencySet: ONE single Metal useResources: call for all unique mutable textures!
      if (!batch.rec_resources.empty()) {
        [enc useResources:batch.rec_resources.data()
                    count:batch.rec_resources.size()
                    usage:MTLResourceUsageRead
                   stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
      }

      const bool use_imp = use_imp_cache && enc_imp.ready;
      for (const auto& d : batch.rec_draws) {
        EncodeOneDraw(enc, d, use_imp);
      }
      [enc endEncoding];
      batch.render_enc = nil;
      ResetBoundState();
    }
    batch.rec_draws.clear();
    batch.rec_resources.clear();
  }

  void EndDrawPass(bool discard_color = false, bool discard_depth = false, bool discard_stencil = false) {
    if (batch.rec_active) {
      FlushRecordedPass(discard_color, discard_depth, discard_stencil);
      return;
    }
    if (batch.render_enc) {
      if (batch.draw_color_surf) {
        const bool dc = use_store_dontcare && discard_color;
        [batch.render_enc setColorStoreAction:(dc ? MTLStoreActionDontCare : MTLStoreActionStore)
                                      atIndex:0];
        if (dc) ++prof_discard;
      }
      if (batch.draw_depth_surf) {
        const bool dd = use_store_dontcare && discard_depth;
        const bool ds = use_store_dontcare && (discard_stencil || (!batch.pass_stencil_used && !batch.draw_depth_surf->has_stencil_data));
        [batch.render_enc setDepthStoreAction:(dd ? MTLStoreActionDontCare : MTLStoreActionStore)];
        [batch.render_enc setStencilStoreAction:(ds ? MTLStoreActionDontCare : MTLStoreActionStore)];
        if (ds && !discard_stencil && !batch.draw_depth_surf->has_stencil_data) {
          batch.draw_depth_surf->stencil_is_zero_lazy = true;
        }
        if (dd || ds) ++prof_discard;
      }
      [batch.render_enc endEncoding];
      batch.render_enc = nil;
    }
    batch.draw_pass_active = false;
    batch.pass_stencil_used = false;
    batch.draw_color_ptr = nullptr;
    batch.draw_depth_ptr = nullptr;
    batch.draw_color_surf = nullptr;
    batch.draw_depth_surf = nullptr;
    ResetBoundState();
  }

  id<MTLBlitCommandEncoder> BlitEncoder() {
    EndDrawPass();
    if (!batch.blit_enc) {
      batch.blit_enc = [batch.cmd_buf blitCommandEncoder];
      if (batch.blit_enc) batch.cmd_buf_encoded = true;
    }
    return batch.blit_enc;
  }

  // Uploads MTLStorageModePrivate textures into a pre-batch command buffer committed strictly
  // BEFORE batch.cmd_buf -> ZERO DrawPass breaks, full Apple10 GPU tiling & SLC savings!
  id<MTLBlitCommandEncoder> PreBlitEncoder() {
    if (!batch.pre_blit_cb) {
      batch.pre_blit_cb = [queue commandBuffer];
    }
    if (!batch.pre_blit_cb) return nil;
    if (!batch.pre_blit_enc) {
      batch.pre_blit_enc = [batch.pre_blit_cb blitCommandEncoder];
    }
    return batch.pre_blit_enc;
  }

  void EndPreBlitEncoder() {
    if (batch.pre_blit_enc) {
      [batch.pre_blit_enc endEncoding];
      batch.pre_blit_enc = nil;
    }
  }

  // Lazy AFBC promotion: upgrades a texture to MTLTextureUsagePixelFormatView ONCE on its first non-identity swizzle.
  // All other 90%+ resolve targets and sampled textures remain AFBC lossless-compressed on Apple10!
  bool PromoteSwizzleCapable(id<MTLTexture> __strong& tex, SwizzleViews& views, uint64_t& last_use,
                             bool is_resolve, uint32_t key, std::string& evidence) {
    if (is_resolve) swizzled_tex_keys.insert(key);
    else swizzled_sampled_keys.insert(key);
    if (!tex || (tex.usage & MTLTextureUsagePixelFormatView) != 0) return true;
    @autoreleasepool {
      MTLTextureDescriptor* d = [MTLTextureDescriptor new];
      d.textureType = tex.textureType;
      d.pixelFormat = tex.pixelFormat;
      d.width = tex.width;
      d.height = tex.height;
      d.depth = tex.depth;
      d.mipmapLevelCount = tex.mipmapLevelCount;
      d.arrayLength = tex.arrayLength;
      d.storageMode = tex.storageMode;
      d.usage = tex.usage | MTLTextureUsagePixelFormatView;
      id<MTLTexture> clone = [device newTextureWithDescriptor:d];
      if (!clone) return MetalError(evidence, "native-metal-afbc-promote");
      id<MTLBlitCommandEncoder> blit = BlitEncoder();
      const NSUInteger slices = (tex.textureType == MTLTextureTypeCube) ? 6u : tex.arrayLength;
      for (NSUInteger sl = 0; sl < slices; ++sl) {
        for (NSUInteger lv = 0; lv < tex.mipmapLevelCount; ++lv) {
          const NSUInteger lw = std::max<NSUInteger>(tex.width >> lv, 1u);
          const NSUInteger lh = std::max<NSUInteger>(tex.height >> lv, 1u);
          [blit copyFromTexture:tex sourceSlice:sl sourceLevel:lv
                   sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(lw, lh, 1)
                      toTexture:clone destinationSlice:sl destinationLevel:lv
              destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
      }
      EndBlitEncoder();
      if (is_resolve) {
        Texture old_t;
        old_t.owned_texture = tex;
        old_t.texture = tex;
        old_t.views = std::move(views);
        old_t.last_use = batch.sequence;
        retired_textures.push_back(std::move(old_t));
        ++textures_retired;
      } else {
        Sampled old_s;
        old_s.texture = tex;
        old_s.views = std::move(views);
        old_s.last_use = batch.sequence;
        retired_sampled.push_back(std::move(old_s));
        ++sampled_retired;
      }
      tex = clone;
      views = SwizzleViews{};
      TrackResidency(clone);
      last_use = batch.sequence;
      ++prof_afbc_promote;
    }
    return true;
  }

  void RetireTextureViews(Texture& t) {
    if (t.views.views.empty()) return;
    if (InFlight(t.last_use) || (batch_open && t.last_use == batch.sequence)) {
      Texture rv;
      rv.views = std::move(t.views);
      rv.last_use = batch_open ? std::max(t.last_use, batch.sequence) : t.last_use;
      retired_textures.push_back(std::move(rv));
    } else {
      UntrackSwizzleViews(t.views);
    }
    t.views.Clear();
  }

  void ReturnOrRetireOwnedTexture(id<MTLTexture> tex, MTLResourceID gpu_id, bool has_pfv,
                                  bool is_depth, uint64_t last_use, bool shared_owned = false) {
    if (!tex) return;
    const MTLTextureUsage req_usage = use_lossless_tex
        ? (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)
        : (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    const bool poolable = !shared_owned && !is_depth && (use_lossless_tex || has_pfv) && (tex.storageMode == MTLStorageModePrivate) &&
                          (tex.pixelFormat == MTLPixelFormatRGBA8Unorm) && (tex.sampleCount == 1u) &&
                          ((tex.usage & req_usage) == req_usage);
    const uint32_t w = uint32_t(tex.width), h = uint32_t(tex.height);
    const size_t sz = size_t(w) * h * 4u;
    if (poolable && free_rt_pool.size() < 96u && free_rt_pool_bytes + sz <= kMaxRtPoolBytes) {
      free_rt_pool.push_back({tex, gpu_id, w, h, last_use});
      free_rt_pool_bytes += sz;
      return;
    }
    if (InFlight(last_use) || (batch_open && last_use == batch.sequence)) {
      Texture old_t;
      old_t.owned_texture = tex;
      old_t.texture = tex;
      old_t.last_use = last_use;
      retired_textures.push_back(std::move(old_t));
      ++textures_retired;
    } else {
      UntrackOwnedTextureIfUnused(tex);
      ++textures_released;
    }
  }

  bool AcquireFromRtPool(uint32_t w, uint32_t h, id<MTLTexture> __strong& out_tex, MTLResourceID& out_gid) {
    const uint64_t completed = completion->Completed();
    for (size_t i = 0; i < free_rt_pool.size(); ++i) {
      auto& e = free_rt_pool[i];
      if (e.w == w && e.h == h && e.last_use <= completed) {
        out_tex = e.texture;
        out_gid = e.gpu_id;
        free_rt_pool_bytes -= size_t(w) * h * 4u;
        if (i + 1 < free_rt_pool.size()) free_rt_pool[i] = std::move(free_rt_pool.back());
        free_rt_pool.pop_back();
        return true;
      }
    }
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    td.usage = use_lossless_tex
        ? (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)
        : (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> fresh = AllocPrivateTexture(td, true);
    if (!fresh) return false;
    out_tex = fresh;
    out_gid = fresh.gpuResourceID;
    return true;
  }

  void ClearRtPool() {
    for (auto& e : free_rt_pool) UntrackResidency(e.texture);
    free_rt_pool.clear();
    free_rt_pool_bytes = 0;
  }

  // v23.12 Zero-Blit Texture Ownership Transfer on full 1x color ClearSurfaces:
  // Hands the finished Surface texture directly to its unique aliased resolve Texture and installs
  // an idle pooled texture into the Surface -> ZERO blit copy, ZERO WAR stall, ZERO cow_misses!
  bool TrySwapAliasedSurface(Surface& surf) {
    if (surf.desc.samples != 1 || surf.desc.format != SurfaceFormat::Color8888 || surf.alias_count == 0) return false;
    std::vector<Texture*> aliased_list;
    aliased_list.reserve(surf.alias_count);
    for (auto& [tkey, t] : textures) {
      if (t.alias_surface_key == surf.desc.key) {
        aliased_list.push_back(&t);
      }
    }
    if (aliased_list.empty()) {
      surf.alias_count = 0;
      return true;
    }
    // CRITICAL: Store any active draw pass on surf BEFORE transferring surf.texture to aliased texture(s)!
    if (IsDrawPassActive() && batch.draw_color_surf == &surf) {
      EndDrawPass(false, false, false);
    }
    const uint32_t mw = surf.tex_w ? surf.tex_w : surf.desc.width;
    const uint32_t mh = surf.tex_h ? surf.tex_h : surf.desc.height;
    id<MTLTexture> fresh_tex = nil;
    MTLResourceID fresh_gid{};
    if (!AcquireFromRtPool(mw, mh, fresh_tex, fresh_gid)) return false;

    const bool multi = (aliased_list.size() > 1u);
    for (Texture* aliased : aliased_list) {
      const uint64_t old_owned_use = aliased->last_use;
      if (aliased->owned_texture && aliased->owned_texture != surf.texture) {
        ReturnOrRetireOwnedTexture(aliased->owned_texture, aliased->owned_gpu_id,
                                   aliased->owned_has_pfv, aliased->depth, old_owned_use, aliased->shared_owned);
      }
      aliased->owned_texture = surf.texture;
      aliased->owned_gpu_id = surf.gpu_id;
      aliased->owned_has_pfv = !use_lossless_tex;
      aliased->shared_owned = multi;
      aliased->texture = surf.texture;
      aliased->gpu_id = surf.gpu_id;
      aliased->has_pfv = !use_lossless_tex;
      aliased->alias_surface_key = 0;
      aliased->last_use = std::max(aliased->last_use, surf.last_use);
    }
    surf.alias_count = 0;
    surf.cow_misses = 0;

    surf.texture = fresh_tex;
    surf.gpu_id = fresh_gid;
    ++prof_swap_res;
    if (__builtin_expect(rp_audit_active, 0) && rp_audit_log.size() < 160u) {
      rp_audit_log.push_back(fmt::format("SWAP({}x{},n={})", surf.desc.width, surf.desc.height, aliased_list.size()));
    }
    return true;
  }

  void DetachTextureAlias(Texture& t) {
    if (t.alias_surface_key == 0) return;
    if (auto sit = surfaces.find(t.alias_surface_key); sit != surfaces.end()) {
      if (sit->second.alias_count > 0) --sit->second.alias_count;
      if (sit->second.cow_misses > 0) --sit->second.cow_misses;
    }
    if (!t.views.views.empty()) {
      if (InFlight(t.last_use) || (batch_open && t.last_use == batch.sequence)) {
        Texture rv;
        rv.views = std::move(t.views);
        rv.last_use = batch_open ? batch.sequence : t.last_use;
        retired_textures.push_back(std::move(rv));
      } else {
        UntrackSwizzleViews(t.views);
      }
      t.views.Clear();
    }
    t.alias_surface_key = 0;
    t.texture = t.owned_texture;
    t.gpu_id = t.owned_gpu_id;
    t.has_pfv = t.owned_has_pfv;
  }

  // Copy-on-Write safety for Lazy 1x Color Resolve: copies out aliased resolve texture ONLY
  // if the underlying source surface is mutated or destroyed before the resolve texture is overwritten.
  bool MaterializeAliasedResolves(uint32_t surf_key, bool match_all, std::string& evidence, bool count_miss = false) {
    if (!match_all) {
      auto sit = surfaces.find(surf_key);
      if (sit == surfaces.end() || sit->second.alias_count == 0) return true;
    }
    for (auto& [tkey, t] : textures) {
      if (t.alias_surface_key == 0) continue;
      if (!match_all && t.alias_surface_key != surf_key) continue;
      auto sit = surfaces.find(t.alias_surface_key);
      if (sit == surfaces.end() || !sit->second.texture) {
        DetachTextureAlias(t);
        continue;
      }
      auto& src = sit->second;
      const char* reason = nullptr;
      if (!OpenBatch(reason)) return MetalError(evidence, reason);
      @autoreleasepool {
        const uint32_t mw = src.tex_w ? src.tex_w : t.width;
        const uint32_t mh = src.tex_h ? src.tex_h : t.height;
        if (!t.owned_texture || t.shared_owned || t.owned_texture.width != mw || t.owned_texture.height != mh || t.depth) {
          if (t.owned_texture) {
            if (InFlight(t.last_use) || (batch_open && t.last_use == batch.sequence)) {
              Texture old_t;
              old_t.owned_texture = t.owned_texture;
              old_t.texture = t.owned_texture;
              old_t.last_use = batch.sequence;
              retired_textures.push_back(std::move(old_t));
              ++textures_retired;
            } else {
              UntrackOwnedTextureIfUnused(t.owned_texture, &t);
            }
            t.owned_texture = nil;
            t.shared_owned = false;
          }
          MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                       width:mw height:mh mipmapped:NO];
          d.usage = use_lossless_tex
              ? (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)
              : (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView);
          t.owned_texture = AllocPrivateTexture(d, true);
          if (!t.owned_texture) return MetalError(evidence, "native-resolve-cow-create");
          t.owned_gpu_id = t.owned_texture.gpuResourceID;
          t.owned_has_pfv = !use_lossless_tex;
          t.shared_owned = false;
        }
        id<MTLBlitCommandEncoder> blit = BlitEncoder();
        [blit copyFromTexture:src.texture
                  sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(mw, mh, 1)
                    toTexture:t.owned_texture
             destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        if (!t.views.views.empty()) {
          Texture rv;
          rv.views = std::move(t.views);
          rv.last_use = batch.sequence;
          retired_textures.push_back(std::move(rv));
          t.views.Clear();
        }
        t.texture = t.owned_texture;
        t.gpu_id = t.owned_gpu_id;
        t.has_pfv = t.owned_has_pfv;
        t.alias_surface_key = 0;
        if (src.alias_count > 0) --src.alias_count;
        if (count_miss && src.cow_misses < 255u) ++src.cow_misses;
        src.last_use = t.last_use = batch.sequence;
        ++prof_cow_mat;
      }
    }
    return true;
  }

  // Copy-on-Write safety for Zero-Copy StageFront: materializes a borrowed stage texture ONLY
  // if the game tries to mutate or release the source before Present() consumes it.
  bool MaterializeBorrowedStage(uint32_t match_key, bool is_surface, bool match_all, std::string& evidence) {
    if (!has_borrowed_stage) return true;
    for (auto& st : stages) {
      if (!st.staged || st.presented || !st.is_borrowed || !st.borrowed_tex) continue;
      if (!match_all && (st.source_key != match_key || st.source_is_surface != is_surface)) continue;
      const char* reason = nullptr;
      if (!OpenBatch(reason)) return MetalError(evidence, reason);
      @autoreleasepool {
        if (!st.texture || st.texture.width != st.width || st.texture.height != st.height) {
          if (st.texture) batch.retained_objs.push_back(st.texture);
          MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                       width:st.width height:st.height mipmapped:NO];
          d.storageMode = MTLStorageModePrivate;
          d.usage = MTLTextureUsageShaderRead;
          st.texture = [device newTextureWithDescriptor:d];
          if (!st.texture) return MetalError(evidence, "native-stage-cow-image");
        }
        id<MTLBlitCommandEncoder> blit = BlitEncoder();
        [blit copyFromTexture:st.borrowed_tex
                  sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(st.width, st.height, 1)
                    toTexture:st.texture
             destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        batch.retained_objs.push_back(st.borrowed_tex);
        st.borrowed_tex = nil;
        st.is_borrowed = false;
        st.last_use = batch.sequence;
      }
    }
    RefreshHasBorrowedStage();
    return true;
  }

  void Reclaim(uint64_t completed) {
    while (!batches_in_flight.empty() && batches_in_flight.front().sequence <= completed) {
      Batch done = std::move(batches_in_flight.front());
      batches_in_flight.pop_front();
      for (auto& page : done.pages) {
        if (page.size == kUploadPageBytes && free_pages.size() < 8) {
          page.used = 0;
          free_pages.push_back(std::move(page));
        } else {
          UntrackResidency(page.buffer);
        }
      }
      if (free_batches.size() < 4) {
        done.pages.clear();
        done.retained_objs.clear();
        done.retained_cpp.clear();
        done.used_resources.clear();
        done.arg_groups.clear();
        done.rec_draws.clear();
        done.rec_resources.clear();
        done.rec_sampled_resolve_keys.clear();
        done.cmd_buf = nil;
        done.pre_blit_cb = nil;
        done.render_enc = nil;
        done.blit_enc = nil;
        done.pre_blit_enc = nil;
        free_batches.push_back(std::move(done));
      }
    }
    std::erase_if(retired_surfaces, [&](const Surface& s) {
      if (s.last_use > completed) return false;
      UntrackResidency(s.texture);
      return true;
    });
    std::vector<id<MTLTexture>> retired_owned_to_untrack;
    std::erase_if(retired_textures, [&](const Texture& t) {
      if (t.last_use > completed) return false;
      if (t.owned_texture) {
        retired_owned_to_untrack.push_back(t.owned_texture);
        ++textures_released;
      }
      UntrackSwizzleViews(t.views);
      return true;
    });
    for (id<MTLTexture> tex : retired_owned_to_untrack) {
      UntrackOwnedTextureIfUnused(tex);
    }
    std::erase_if(retired_sampled, [&](const Sampled& s) {
      if (s.last_use > completed) return false;
      UntrackResidency(s.texture);
      UntrackSwizzleViews(s.views);
      for (const auto& sl : s.ring) {
        UntrackResidency(sl.texture);
        UntrackSwizzleViews(sl.views);
      }
      ++sampled_released;
      return true;
    });
    std::erase_if(retired_buffers, [&](const Buffer& b) {
      if (b.last_use > completed) return false;
      ++buffers_released;
      return true;
    });
    std::erase_if(retired_ui_textures, [&](const UiTexture& t) { return t.last_use <= completed; });
    if (free_rt_pool.size() > 80u) {
      size_t pool_rem = free_rt_pool.size();
      std::erase_if(free_rt_pool, [&](const FreeRtEntry& e) {
        if (pool_rem <= 64u || e.last_use > completed) return false;
        --pool_rem;
        free_rt_pool_bytes -= size_t(e.w) * e.h * 4u;
        UntrackResidency(e.texture);
        return true;
      });
    }
  }

  bool OpenBatch(const char*& reason) {
    if (batch_open) return true;
    Reclaim(completion->Completed());
    if (next_sequence == UINT64_MAX) {
      reason = "native-metal-sequence-exhausted";
      return false;
    }
    @autoreleasepool {
      id<MTLCommandBuffer> cb = use_unretained_cb
          ? [queue commandBufferWithUnretainedReferences]
          : [queue commandBuffer];
      if (!cb) {
        reason = "native-metal-command-buffer";
        return false;
      }
      if (!free_batches.empty()) {
        batch = std::move(free_batches.back());
        free_batches.pop_back();
        batch.pages.clear();
        batch.retained_objs.clear();
        batch.retained_cpp.clear();
        batch.used_resources.clear();
        batch.arg_groups.clear();
        batch.has_last_arg = false;
        batch.operations = 0;
        batch.draws_in_batch = 0;
        batch.cmd_buf_encoded = false;
        batch.draw_pass_active = false;
        batch.rec_active = false;
        batch.rec_clear_c = batch.rec_clear_d = batch.rec_clear_s = false;
        batch.rec_draws.clear();
        batch.rec_resources.clear();
        batch.rec_sampled_resolve_keys.clear();
        batch.pass_stencil_used = false;
        batch.draw_color_ptr = nullptr;
        batch.draw_depth_ptr = nullptr;
        batch.draw_color_surf = nullptr;
        batch.draw_depth_surf = nullptr;
        batch.vs_uploaded_chunk_gen = {};
        batch.ps_uploaded_chunk_gen = {};
        batch.vs_uploaded_bytes = batch.ps_uploaded_bytes = 0;
        batch.vs_constants = batch.ps_constants = 0;
        batch.last_shared_gpu = 0;
        batch.bindings_valid = false;
        batch.bound_vs_arg_buf = nullptr;
        batch.bound_vs_off0 = batch.bound_vs_off3 = NSUIntegerMax;
        batch.bound_vs_set2_buf = nullptr;
        batch.bound_vs_set2_off = NSUIntegerMax;
        batch.bound_fs_arg_buf = nullptr;
        batch.bound_fs_off0 = batch.bound_fs_off3 = NSUIntegerMax;
        batch.bound_fs_set2_buf = nullptr;
        batch.bound_fs_set2_off = NSUIntegerMax;
        batch.bound_stream_count = 0;
      } else {
        batch = Batch{};
        batch.arg_groups.reserve(512);
        batch.rec_draws.reserve(2048);
        batch.rec_resources.reserve(64);
        batch.rec_sampled_resolve_keys.reserve(16);
      }
      batch.sequence = next_sequence;
      batch.cmd_buf = cb;
      batch.pre_blit_cb = nil;
      batch.pre_blit_enc = nil;
      // v16: pre_blit_cb is committed strictly BEFORE cb on the same serial MTLCommandQueue
      // with tracked destination textures -> FIFO ordered without unconditional MTLSharedEvent wait!
      batch_open = true;
    }
    return true;
  }

  bool SubmitCommandBuffer(id<MTLCommandBuffer> cb, uint64_t seq, const char*& reason,
                           id<MTLCommandBuffer> pre_cb = nil,
                           id<MTLSharedEvent> pre_event = nil, uint64_t pre_event_val = 0) {
    naruto_ios_gpu_enter();
    MetalCompletion* comp = completion.get();
    std::atomic<uint64_t>* gpu_ns_acc = &prof_gpu_ns;
    std::atomic<uint64_t>* frm_gpu_acc = &frame_gpu_ns;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> doneCb) {
      const double g0 = doneCb.GPUStartTime;
      const double g1 = doneCb.GPUEndTime;
      if (g1 > g0 && (g1 - g0) < 1.0) {
        const uint64_t dns = static_cast<uint64_t>((g1 - g0) * 1e9);
        gpu_ns_acc->fetch_add(dns, std::memory_order_relaxed);
        frm_gpu_acc->fetch_add(dns, std::memory_order_relaxed);
      }
      const bool isErr = (doneCb.status == MTLCommandBufferStatusError);
      std::string msg;
      if (isErr) {
        msg = (doneCb.error && doneCb.error.localizedDescription)
                  ? doneCb.error.localizedDescription.UTF8String
                  : "metal-error";
        static std::atomic<uint32_t> s_gpu_errs{0};
        const uint32_t n = s_gpu_errs.fetch_add(1, std::memory_order_relaxed) + 1;
        if (n <= 16u) {
          std::fprintf(stderr, "[ios_metal][GPU ERR #%u] seq=%llu: %s\n",
                       n, (unsigned long long)seq, msg.c_str());
        }
      }
      comp->OnCompleted(seq, isErr, msg);
    }];

    bool committed = false;
    CommitResidency();
    const bool authorized = failures->Authorize([&] {
      unproved_execution = true;
      comp->OnSubmitted(seq);
      if (pre_cb) {
        [pre_cb commit];
      }
      [cb commit];
      committed = true;
    });
    naruto_ios_gpu_leave();

    if (!authorized || !committed) {
      reason = "native-metal-submit-refused";
      return false;
    }
    unproved_execution = false;
    pending_sequence = seq;
    ++next_sequence;
    profile::Count(profile::kSubmissions, 1);
    return true;
  }

  bool CloseBatch(const char*& reason) {
    if (!batch_open) return true;
    if (failures->Failed()) {
      reason = "native-metal-batch-refused-after-failure";
      return false;
    }
    profile::Timer submit_time(profile::kEngineSubmit);
    EndDrawPass();
    EndBlitEncoder();
    EndPreBlitEncoder();
    batch_open = false;
    const uint64_t seq = batch.sequence;
    id<MTLCommandBuffer> cb = batch.cmd_buf;
    id<MTLCommandBuffer> pre_cb = batch.pre_blit_cb;
    id<MTLSharedEvent> pre_ev = batch.pre_event;
    const uint64_t pre_val = batch.pre_event_val;
    if (pre_cb && !batch.cmd_buf_encoded) {
      cb = pre_cb;
      pre_cb = nil;
    }
    if (!SubmitCommandBuffer(cb, seq, reason, pre_cb, pre_ev, pre_val)) {
      batch = Batch{};
      return false;
    }
    saw_shadow_draw_in_batch = false;
    ++batches_closed;
    batches_in_flight.push_back(std::move(batch));
    batch = Batch{};
    return true;
  }

  bool Upload(size_t bytes, UploadPage*& out_page, size_t& out_offset) {
    if (!bytes) bytes = 16;
    if (!batch.pages.empty()) {
      auto& cur = batch.pages.back();
      const size_t at = (cur.used + kUploadAlign - 1) & ~(kUploadAlign - 1);
      if (at + bytes <= cur.size) {
        cur.used = at + bytes;
        out_page = &cur;
        out_offset = at;
        return true;
      }
    }
    UploadPage next;
    if (bytes <= kUploadPageBytes && !free_pages.empty()) {
      next = std::move(free_pages.back());
      free_pages.pop_back();
    } else {
      const size_t alloc_sz = bytes <= kUploadPageBytes ? kUploadPageBytes : ((bytes + 0xFFFF) & ~size_t(0xFFFF));
      const MTLResourceOptions opts = use_upload_wc
          ? (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked)
          : (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked);
      id<MTLBuffer> buf = [device newBufferWithLength:alloc_sz options:opts];
      if (!buf) return false;
      next.buffer = buf;
      next.mapped = static_cast<uint8_t*>([buf contents]);
      next.gpu_address = [buf gpuAddress];
      next.size = alloc_sz;
      TrackResidency(buf);
      ++upload_pages_created;
    }
    next.used = bytes;
    batch.pages.push_back(std::move(next));
    out_page = &batch.pages.back();
    out_offset = 0;
    return true;
  }

  void UseResourceInPass(id<MTLResource> res, MTLResourceUsage usage) {
    if (!res || !batch.render_enc) return;
    const void* ptr = (__bridge const void*)res;
    if (batch.used_resources.insert(ptr).second) {
      [batch.render_enc useResource:res usage:usage stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
    }
  }

  id<MTLDepthStencilState> GetDepthStencilState(const std::array<uint32_t, 21>& w) {
    DssKey k{{w[2], w[3], w[4] & 7u, w[12], w[13], w[14], w[15], w[16]}};
    {
      std::lock_guard lk(dss_mtx);
      if (auto it = dss_cache.find(k); it != dss_cache.end()) return it->second;
    }
    MTLDepthStencilDescriptor* d = [MTLDepthStencilDescriptor new];
    d.depthCompareFunction = w[2] ? MetalCompare(w[4]) : MTLCompareFunctionAlways;
    d.depthWriteEnabled = (w[2] && w[3]) ? YES : NO;
    if (w[12]) {
      auto makeFace = [&](uint32_t v) {
        MTLStencilDescriptor* f = [MTLStencilDescriptor new];
        f.stencilCompareFunction = MetalCompare(v);
        f.stencilFailureOperation = MetalStencilOp(v >> 3);
        f.depthStencilPassOperation = MetalStencilOp(v >> 6);
        f.depthFailureOperation = MetalStencilOp(v >> 9);
        f.readMask = w[15];
        f.writeMask = w[16];
        return f;
      };
      d.frontFaceStencil = makeFace(w[13]);
      d.backFaceStencil = makeFace(w[14]);
    }
    id<MTLDepthStencilState> state = [device newDepthStencilStateWithDescriptor:d];
    std::lock_guard lk(dss_mtx);
    auto [it, inserted] = dss_cache.emplace(k, state);
    return it->second;
  }

  MTLResourceID GetSamplerId(const DrawTexture& t, int eff_tier, uint32_t tex_levels = 1u) {
    const float max_af = std::max(1.0f, std::min(16.0f, thermal_aniso_cap));
    const uint32_t af = t.anisotropic ? uint32_t(std::clamp(float(t.max_anisotropy), 1.0f, max_af)) : 1u;
    float lod_floor = 0.0f;
    if (use_distant_lod && !t.resolved && tex_levels >= 6u && eff_tier >= 1) {
      lod_floor = (eff_tier >= 2) ? 1.0f : 0.5f;
    }
    const float min_lod = std::max(t.min_lod, lod_floor);
    const float max_lod = std::max(t.max_lod, min_lod);
    uint32_t border_kind = 0;
    if (t.border_color[3] >= 0.5f) {
      border_kind = (t.border_color[0] == 1.0f && t.border_color[1] == 1.0f && t.border_color[2] == 1.0f) ? 2u : 1u;
    }
    const bool mip_linear = !(use_thermal_mip && eff_tier >= 1) && (t.mip_filter == Filter::kLinear);
    const SamplerKey key{
        uint64_t(t.min_filter) | (uint64_t(t.mag_filter) << 4) | (uint64_t(mip_linear ? 1u : 0u) << 8) |
            (uint64_t(t.address_u) << 12) | (uint64_t(t.address_v) << 16) | (uint64_t(t.address_w) << 20) |
            (uint64_t(af) << 24) | (uint64_t(border_kind) << 32),
        uint64_t(std::bit_cast<uint32_t>(min_lod)) |
            (uint64_t(std::bit_cast<uint32_t>(max_lod)) << 32),
    };
    if (has_last_sampler && key == last_sampler_key) return last_sampler_rid;
    if (auto it = sampler_cache.find(key); it != sampler_cache.end()) {
      has_last_sampler = true;
      last_sampler_key = key;
      last_sampler_rid = it->second.rid;
      return it->second.rid;
    }

    MTLSamplerDescriptor* d = [MTLSamplerDescriptor new];
    d.supportArgumentBuffers = YES;
    d.minFilter = (t.min_filter == Filter::kLinear) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.magFilter = (t.mag_filter == Filter::kLinear) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.mipFilter = mip_linear ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
    d.sAddressMode = MetalAddressMode(t.address_u);
    d.tAddressMode = MetalAddressMode(t.address_v);
    d.rAddressMode = MetalAddressMode(t.address_w);
    d.maxAnisotropy = af;
    d.lodMinClamp = min_lod;
    d.lodMaxClamp = max_lod;
    d.borderColor = (border_kind == 2) ? MTLSamplerBorderColorOpaqueWhite
                  : (border_kind == 1) ? MTLSamplerBorderColorOpaqueBlack
                                       : MTLSamplerBorderColorTransparentBlack;
    id<MTLSamplerState> made = [device newSamplerStateWithDescriptor:d];
    if (made) {
      const MTLResourceID rid = made.gpuResourceID;
      sampler_cache.emplace(key, SamplerEntry{made, rid});
      has_last_sampler = true;
      last_sampler_key = key;
      last_sampler_rid = rid;
      return rid;
    }
    return default_sampler_id;
  }

  id<MTLFunction> LoadFunction(const ShaderRef& ref) {
    const std::string fn_name = SanitizeFunctionName(ref.key);
    NSString* ns_name = [NSString stringWithUTF8String:fn_name.c_str()];
    id<MTLFunction> base_fn = [library newFunctionWithName:ns_name];
    if (!base_fn) {
      std::fprintf(stderr, "[ios_metal][ERR] Missing Metal function '%s' (key='%s')\n",
                   fn_name.c_str(), ref.key.c_str());
      return nil;
    }
    NSDictionary<NSString*, MTLFunctionConstant*>* fcs = base_fn.functionConstantsDictionary;
    if (fcs && fcs.count > 0) {
      MTLFunctionConstantValues* fcv = [MTLFunctionConstantValues new];
      const uint32_t spec_u32 = ref.spec_value & ref.spec_mask;
      const int32_t spec_s32 = static_cast<int32_t>(spec_u32);
      const bool spec_bool = (spec_u32 != 0);
      for (MTLFunctionConstant* fc in fcs.allValues) {
        if (fc.index == 0) {
          if (fc.type == MTLDataTypeInt) {
            [fcv setConstantValue:&spec_s32 type:MTLDataTypeInt atIndex:0];
          } else if (fc.type == MTLDataTypeBool) {
            [fcv setConstantValue:&spec_bool type:MTLDataTypeBool atIndex:0];
          } else {
            [fcv setConstantValue:&spec_u32 type:MTLDataTypeUInt atIndex:0];
          }
        }
      }
      NSError* err = nil;
      id<MTLFunction> spec_fn = [library newFunctionWithName:ns_name constantValues:fcv error:&err];
      if (spec_fn) return spec_fn;
    }
    return base_fn;
  }

  NativeResult MakeGraphicsPipeline(const PipelineDesc& d, PipelineSet::Pipeline& out) {
    @autoreleasepool {
      const auto& w = d.state;
      if (d.vs.key.empty() || (!w[17] && d.ps.key.empty())) {
        return NativeResult::Failed("native-metal-shader-missing", -1);
      }
      id<MTLFunction> vs_fn = LoadFunction(d.vs);
      if (!vs_fn) return NativeResult::Failed("native-metal-vs-missing", -2);
      id<MTLFunction> ps_fn = nil;
      if (!w[17]) {
        if (diag_null_ps) {
          ps_fn = [library newFunctionWithName:@"naruto_diag_null_ps"];
        }
        if (!ps_fn) ps_fn = LoadFunction(d.ps);
        if (!ps_fn) return NativeResult::Failed("native-metal-ps-missing", -3);
      }

      MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
      desc.vertexFunction = vs_fn;
      desc.fragmentFunction = ps_fn;
      // v16: Mark argument buffers (0..3), push constants (4) and vertex streams (8..15) immutable
      for (NSUInteger bi = 0; bi <= 4; ++bi) {
        desc.vertexBuffers[bi].mutability = MTLMutabilityImmutable;
        if (ps_fn) desc.fragmentBuffers[bi].mutability = MTLMutabilityImmutable;
      }
      for (NSUInteger bi = 8; bi <= 15; ++bi) {
        desc.vertexBuffers[bi].mutability = MTLMutabilityImmutable;
      }
      desc.rasterSampleCount = std::max(1u, w[8]);
      desc.alphaToCoverageEnabled = w[11] ? YES : NO;

      // Build vertex descriptor (streams live at Metal buffer indices 8..15 -> zero collision with argbufs 0..3 & push 4!)
      std::set<uint32_t> consumed;
      if (vs_fn.vertexAttributes.count > 0) {
        for (MTLVertexAttribute* va in vs_fn.vertexAttributes) {
          if (va.active) consumed.insert(uint32_t(va.attributeIndex));
        }
      } else if (d.vs.Present()) {
        consumed = ParseConsumedSpirvInputs(*d.vs.bytes);
      }
      MTLVertexDescriptor* vdesc = [MTLVertexDescriptor vertexDescriptor];
      std::set<uint32_t> used_locs, used_slots;
      if (d.elements) {
        for (const auto& e : *d.elements) {
          const auto it = vertex_locations.find(std::string(e.semantic) + std::to_string(e.semantic_index));
          if (it != vertex_locations.end() && !consumed.count(it->second)) continue;
          if (it == vertex_locations.end() || !used_locs.insert(it->second).second) {
            return NativeResult::Failed("native-metal-vertex-location", -4);
          }
          const MTLVertexFormat vf = MetalVertexFormat(e.format);
          if (vf == MTLVertexFormatInvalid) {
            return NativeResult::Failed("native-metal-vertex-format", -5);
          }
          const NSUInteger buf_idx = 8u + e.slot;
          vdesc.attributes[it->second].format = vf;
          vdesc.attributes[it->second].offset = e.offset;
          vdesc.attributes[it->second].bufferIndex = buf_idx;
          if (used_slots.insert(e.slot).second) {
            vdesc.layouts[buf_idx].stride = MTLBufferLayoutStrideDynamic;
            vdesc.layouts[buf_idx].stepFunction = MTLVertexStepFunctionPerVertex;
            vdesc.layouts[buf_idx].stepRate = 1;
          }
        }
      }
      if (!used_locs.empty()) desc.vertexDescriptor = vdesc;

      if (w[18]) {
        MTLRenderPipelineColorAttachmentDescriptor* ca = desc.colorAttachments[0];
        ca.pixelFormat = MTLPixelFormatRGBA8Unorm;
        bool ok = true;
        const uint32_t bc = w[0];
        const bool blend_on = (bc != 0x00010001u) && !w[17];
        ca.blendingEnabled = blend_on ? YES : NO;
        if (blend_on) {
          ca.sourceRGBBlendFactor = MetalBlendFactor(bc & 31u, false, ok);
          ca.destinationRGBBlendFactor = MetalBlendFactor((bc >> 8) & 31u, false, ok);
          ca.rgbBlendOperation = MetalBlendOp((bc >> 5) & 7u, ok);
          ca.sourceAlphaBlendFactor = MetalBlendFactor((bc >> 16) & 31u, true, ok);
          ca.destinationAlphaBlendFactor = MetalBlendFactor((bc >> 24) & 31u, true, ok);
          ca.alphaBlendOperation = MetalBlendOp((bc >> 21) & 7u, ok);
          if (!ok) return NativeResult::Failed("native-metal-blend", -6);
        }
        MTLColorWriteMask mask = MTLColorWriteMaskNone;
        if (!w[17]) {
          if (w[1] & 1u) mask |= MTLColorWriteMaskRed;
          if (w[1] & 2u) mask |= MTLColorWriteMaskGreen;
          if (w[1] & 4u) mask |= MTLColorWriteMaskBlue;
          if (w[1] & 8u) mask |= MTLColorWriteMaskAlpha;
        }
        ca.writeMask = mask;
      }

      if (w[9]) {
        desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        desc.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
      }

      {
        std::unique_lock lk(archive_mtx, std::try_to_lock);
        if (lk.owns_lock() && binary_archive) desc.binaryArchives = @[binary_archive];
      }

      NSError* err = nil;
      id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:desc error:&err];
      if (!pso) {
        std::fprintf(stderr, "[ios_metal][ERR] PSO build failed vs=%s ps=%s: %s\n",
                     d.vs.key.c_str(), d.ps.key.c_str(),
                     err ? err.localizedDescription.UTF8String : "unknown");
        return NativeResult::Failed("native-metal-pso", -7);
      }

      {
        std::unique_lock lk(archive_mtx, std::try_to_lock);
        if (lk.owns_lock()) {
          vs_ps_pairs.emplace(d.vs.key, w[17] ? std::string("<depth_only>") : d.ps.key);
          if (binary_archive && !diag_null_ps) {
            NSError* aerr = nil;
            if ([binary_archive addRenderPipelineFunctionsWithDescriptor:desc error:&aerr]) {
              archive_added.fetch_add(1, std::memory_order_relaxed);
            }
          }
        }
      }

      auto obj = std::make_shared<MetalPipelineObj>();
      obj->pso = pso;
      obj->dss = GetDepthStencilState(w);
      obj->cull = (w[5] && w[6]) ? MTLCullModeNone : w[5] ? MTLCullModeFront : w[6] ? MTLCullModeBack : MTLCullModeNone;
      obj->front = w[7] ? MTLWindingCounterClockwise : MTLWindingClockwise;
      if (((w[19] & 0x7FFFFFFFu) != 0u) || ((w[20] & 0x7FFFFFFFu) != 0u)) {
        const uint32_t mag19 = w[19] & 0x7FFFFFFFu;
        const int32_t raw_bias = static_cast<int32_t>(w[19]);
        // Zero-UB auto-decode: +0.0/-0.0 -> 0; small signed int [-1e6, 1e6] -> int; IEEE-754 float otherwise.
        float decoded_bias = 0.0f;
        if (mag19 != 0u) {
          decoded_bias = (raw_bias >= -1000000 && raw_bias <= 1000000)
              ? static_cast<float>(raw_bias)
              : std::bit_cast<float>(w[19]);
        }
        bool scaled_norm = false;
        // v23.10 FIX: Xbox 360 / D3D9 D3DRS_DEPTHBIAS is normalized in [0,1] (e.g. -0.0001f).
        // Metal Depth32Float setDepthBias multiplies by r = 2^(exp(z)-23) = 2^-24 for z in [0.5,1).
        // Passing -0.0001f unscaled produces -6e-12 (~0 ULPs) -> severe shadow/decal Z-fighting!
        if (std::isfinite(decoded_bias) && decoded_bias != 0.0f && std::fabs(decoded_bias) < 0.05f) {
          decoded_bias *= 16777216.0f;
          scaled_norm = true;
        }
        float decoded_slope = ((w[20] & 0x7FFFFFFFu) == 0u) ? 0.0f : std::bit_cast<float>(w[20]);
        if (!std::isfinite(decoded_bias)) decoded_bias = 0.0f;
        if (!std::isfinite(decoded_slope)) decoded_slope = 0.0f;
        obj->depth_bias = decoded_bias * depth_bias_scale;
        obj->depth_slope = decoded_slope * depth_slope_scale;
        static std::atomic<uint32_t> s_bias_logs{0};
        if (s_bias_logs.fetch_add(1, std::memory_order_relaxed) < 16u) {
          std::fprintf(stderr, "[ios_metal][BIAS] w19=0x%08x (norm24=%d) -> %.3f | w20=0x%08x -> %.4f (depthOnly=%u df=%u)\n",
                       w[19], scaled_norm ? 1 : 0, obj->depth_bias, w[20], obj->depth_slope, w[17], w[4] & 7u);
        }
      } else {
        obj->depth_bias = 0.0f;
        obj->depth_slope = 0.0f;
      }
      obj->depth_only = w[17] != 0;
      obj->has_color = w[18] != 0;
      obj->has_depth = w[9] != 0;
      obj->depth_enable = w[2] != 0;
      obj->depth_write = (w[2] != 0) && (w[3] != 0);
      obj->depth_func = static_cast<uint8_t>(w[4] & 7u);
      obj->stencil_enable = w[12] != 0;
      obj->blending_enabled = (w[18] != 0) && (w[0] != 0x00010001u) && (w[17] == 0);
      obj->writes_color = (w[18] != 0) && (w[17] == 0) && ((w[1] & 15u) != 0);
      obj->has_discard = (!w[17] && d.ps.Present()) ? HasSpirvDiscard(*d.ps.bytes) : false;
      uint8_t vs_bail = 0, ps_bail = 0;
      obj->vs_const_bytes = d.vs.Present() ? ParseSpirvMaxConstBytes(*d.vs.bytes, 0u, &vs_bail) : 4096u;
      obj->ps_const_bytes = (!w[17] && d.ps.Present()) ? ParseSpirvMaxConstBytes(*d.ps.bytes, 1u, &ps_bail) : 64u;
      static std::atomic<uint32_t> s_trim_ok_logs{0}, s_trim_bail_logs{0};
      if ((obj->vs_const_bytes < 4096u || (!w[17] && obj->ps_const_bytes < 4096u)) &&
          s_trim_ok_logs.fetch_add(1, std::memory_order_relaxed) < 10u) {
        std::fprintf(stderr, "[ios_metal][TRIM] vs=%uB(b%u) ps=%uB(b%u) (%s / %s)\n",
                     obj->vs_const_bytes, vs_bail, obj->ps_const_bytes, ps_bail, d.vs.key.c_str(), d.ps.key.c_str());
      } else if ((vs_bail != 0u || (!w[17] && ps_bail != 0u)) &&
                 s_trim_bail_logs.fetch_add(1, std::memory_order_relaxed) < 4u) {
        std::fprintf(stderr, "[ios_metal][TRIM-BAIL] vs=%uB(b%u) ps=%uB(b%u) (%s / %s)\n",
                     obj->vs_const_bytes, vs_bail, obj->ps_const_bytes, ps_bail, d.vs.key.c_str(), d.ps.key.c_str());
      }
      obj->samples = std::max(1u, w[8]);
      out = std::move(obj);
      prof_pso_new.fetch_add(1, std::memory_order_relaxed);
      return {};
    }
  }

  void InitBinaryArchive() {
    std::lock_guard lk(archive_mtx);
    if (binary_archive) return;
    if (!archive_save_queue) {
      dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
      archive_save_queue = dispatch_queue_create("local.narutorise.metal.archive", attr);
    }
    if (auto* rt = rex::Runtime::instance(); rt && !rt->cache_root().empty()) {
      archive_path = rt->cache_root() / "native-metal-pipelines-v23_17.metallib";
    } else if (const char* home = std::getenv("HOME"); home && home[0]) {
      archive_path = std::filesystem::path(home) / "Documents/user/cache/native-metal-pipelines-v23_17.metallib";
    }
    MTLBinaryArchiveDescriptor* desc = [MTLBinaryArchiveDescriptor new];
    if (!archive_path.empty() && std::filesystem::exists(archive_path)) {
      desc.url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:archive_path.c_str()]];
    }
    NSError* err = nil;
    binary_archive = [device newBinaryArchiveWithDescriptor:desc error:&err];
    if (!binary_archive && desc.url) {
      desc.url = nil;
      binary_archive = [device newBinaryArchiveWithDescriptor:desc error:&err];
    }
    std::fprintf(stderr, "[ios_metal] MTLBinaryArchive %s (%s)\n",
                 binary_archive ? "ready" : "unavailable", archive_path.c_str());
  }

  void SaveBinaryArchive() {
    std::lock_guard lk(archive_mtx);
    if (!binary_archive || archive_path.empty()) return;
    const uint64_t added = archive_added.load(std::memory_order_relaxed);
    if (added == archive_saved.load(std::memory_order_relaxed)) return;
    std::error_code ec;
    std::filesystem::create_directories(archive_path.parent_path(), ec);
    const std::string tmp_path = archive_path.string() + ".tmp";
    NSURL* tmp_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp_path.c_str()]];
    NSError* err = nil;
    if ([binary_archive serializeToURL:tmp_url error:&err]) {
      if (std::rename(tmp_path.c_str(), archive_path.c_str()) == 0) {
        archive_saved.store(added, std::memory_order_release);
        std::fprintf(stderr, "[ios_metal] Saved MTLBinaryArchive (%llu PSOs) -> %s\n",
                     (unsigned long long)added, archive_path.c_str());
      } else {
        std::remove(tmp_path.c_str());
      }
    } else {
      std::remove(tmp_path.c_str());
    }
    if (vs_ps_pairs.size() > vs_ps_pairs_saved) {
      std::filesystem::path pairs_path = archive_path.parent_path().parent_path() / "logs/vs_ps_pairs.txt";
      std::filesystem::create_directories(pairs_path.parent_path(), ec);
      if (FILE* pf = std::fopen(pairs_path.c_str(), "w")) {
        for (const auto& [vk, pk] : vs_ps_pairs) {
          std::fprintf(pf, "%s\t%s\n", vk.c_str(), pk.c_str());
        }
        std::fclose(pf);
        vs_ps_pairs_saved = vs_ps_pairs.size();
      }
    }
  }

  void SaveBinaryArchiveAsync() {
    if (!binary_archive || archive_path.empty() || !archive_save_queue) return;
    const uint64_t added = archive_added.load(std::memory_order_relaxed);
    if (added == archive_saved.load(std::memory_order_relaxed)) return;
    if (archive_save_in_flight.exchange(true, std::memory_order_acq_rel)) return;
    State* self = this;
    dispatch_async(archive_save_queue, ^{
      @autoreleasepool {
        self->SaveBinaryArchive();
      }
      self->archive_save_in_flight.store(false, std::memory_order_release);
    });
  }

  bool EnsureBuiltInPipelines(std::string& evidence) {
    if (pso_present) return true;
    @autoreleasepool {
      id<MTLFunction> fs_vs = [library newFunctionWithName:@"naruto_pass_fullscreen_vs"];
      if (!fs_vs) return MetalError(evidence, "native-metal-pass-vs-missing");

      auto makePass = [&](NSString* ps_name, MTLPixelFormat color_fmt, bool alpha_blend,
                          id<MTLRenderPipelineState> __strong& out_pso) -> bool {
        id<MTLFunction> ps = [library newFunctionWithName:ps_name];
        if (!ps) return false;
        MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = fs_vs;
        d.fragmentFunction = ps;
        d.colorAttachments[0].pixelFormat = color_fmt;
        if (alpha_blend) {
          d.colorAttachments[0].blendingEnabled = YES;
          d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
          d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
          d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
          d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        }
        NSError* err = nil;
        out_pso = [device newRenderPipelineStateWithDescriptor:d error:&err];
        if (!out_pso) {
          std::fprintf(stderr, "[ios_metal][ERR] BuiltIn PSO '%s' failed: %s\n",
                       ps_name.UTF8String, err ? err.localizedDescription.UTF8String : "unknown");
        }
        return out_pso != nil;
      };

      if (!makePass(@"naruto_present_ps", MTLPixelFormatBGRA8Unorm, false, pso_present) ||
          !makePass(@"naruto_present_gamma_ps", MTLPixelFormatRGBA8Unorm, false, pso_present_gamma) ||
          !makePass(@"naruto_present_blit_ps", MTLPixelFormatBGRA8Unorm, false, pso_present_blit) ||
          !makePass(@"naruto_depth_resolve_ms_ps", MTLPixelFormatR32Float, false, pso_depth_resolve_ms) ||
          !makePass(@"naruto_depth_resolve_single_ps", MTLPixelFormatR32Float, false, pso_depth_resolve_single) ||
          !makePass(@"naruto_sample_resolve_ps", MTLPixelFormatRGBA8Unorm, false, pso_sample_resolve)) {
        return MetalError(evidence, "native-metal-pass-pipelines");
      }

      // UI pipeline
      id<MTLFunction> ui_vs = [library newFunctionWithName:@"naruto_ui_vs"];
      id<MTLFunction> ui_ps = [library newFunctionWithName:@"naruto_ui_ps"];
      if (!ui_vs || !ui_ps) return MetalError(evidence, "native-metal-ui-shaders");
      MTLRenderPipelineDescriptor* ud = [MTLRenderPipelineDescriptor new];
      ud.vertexFunction = ui_vs;
      ud.fragmentFunction = ui_ps;
      ud.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      ud.colorAttachments[0].blendingEnabled = YES;
      ud.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
      ud.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
      ud.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
      ud.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
      MTLVertexDescriptor* uv = [MTLVertexDescriptor vertexDescriptor];
      uv.attributes[0].format = MTLVertexFormatFloat2;
      uv.attributes[0].offset = offsetof(UiVertex, x);
      uv.attributes[0].bufferIndex = 0;
      uv.attributes[1].format = MTLVertexFormatFloat2;
      uv.attributes[1].offset = offsetof(UiVertex, u);
      uv.attributes[1].bufferIndex = 0;
      uv.attributes[2].format = MTLVertexFormatUChar4Normalized;
      uv.attributes[2].offset = offsetof(UiVertex, color);
      uv.attributes[2].bufferIndex = 0;
      uv.layouts[0].stride = sizeof(UiVertex);
      ud.vertexDescriptor = uv;
      NSError* err = nil;
      pso_ui = [device newRenderPipelineStateWithDescriptor:ud error:&err];
      if (!pso_ui) return MetalError(evidence, "native-metal-ui-pso");

      // Clear depth-stencil states for partial-rect depth/stencil clears
      auto makeClearDss = [&](bool z, bool s) {
        MTLDepthStencilDescriptor* dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = z ? YES : NO;
        if (s) {
          MTLStencilDescriptor* sd = [MTLStencilDescriptor new];
          sd.stencilCompareFunction = MTLCompareFunctionAlways;
          sd.stencilFailureOperation = MTLStencilOperationReplace;
          sd.depthFailureOperation = MTLStencilOperationReplace;
          sd.depthStencilPassOperation = MTLStencilOperationReplace;
          sd.readMask = 0xFF;
          sd.writeMask = 0xFF;
          dd.frontFaceStencil = sd;
          dd.backFaceStencil = sd;
        }
        return [device newDepthStencilStateWithDescriptor:dd];
      };
      dss_clear_depth = makeClearDss(true, false);
      dss_clear_stencil = makeClearDss(false, true);
      dss_clear_ds = makeClearDss(true, true);
    }
    return true;
  }

  id<MTLRenderPipelineState> GetClearColorPso(uint32_t samples) {
    if (auto it = pso_clear_color.find(samples); it != pso_clear_color.end()) return it->second;
    MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"naruto_pass_fullscreen_vs"];
    d.fragmentFunction = [library newFunctionWithName:@"naruto_clear_color_ps"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    d.rasterSampleCount = std::max(1u, samples);
    NSError* err = nil;
    id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:d error:&err];
    if (pso) pso_clear_color.emplace(samples, pso);
    return pso;
  }

  id<MTLRenderPipelineState> GetClearDepthPso(uint32_t samples) {
    if (auto it = pso_clear_depth.find(samples); it != pso_clear_depth.end()) return it->second;
    MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"naruto_clear_vs"];
    d.fragmentFunction = nil;
    d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    d.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    d.rasterSampleCount = std::max(1u, samples);
    NSError* err = nil;
    id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:d error:&err];
    if (pso) pso_clear_depth.emplace(samples, pso);
    return pso;
  }

  bool EnsureGraphics(std::string& evidence) {
    if (graphics_ready) return true;
    std::string error;
    const auto* package = EmbeddedShaderPackage(ShaderFormat::kSpirv, error);
    std::smatch block;
    const std::regex section(R"("vertex_input_locations"\s*:\s*\{([^}]+)\})");
    if (!package || !std::regex_search(package->manifest, block, section)) {
      return MetalError(evidence, "native-metal-vertex-location-manifest");
    }
    const std::string entries = block[1];
    const std::regex entry(R"re("([A-Z]+[0-9]+)"\s*:\s*\[\s*([0-9]+)\s*\])re");
    for (std::sregex_iterator it(entries.begin(), entries.end(), entry), end; it != end; ++it) {
      vertex_locations[(*it)[1]] = uint32_t(std::stoul((*it)[2]));
    }
    if (vertex_locations.empty()) return MetalError(evidence, "native-metal-vertex-locations-empty");
    if (!EnsureBuiltInPipelines(evidence)) return false;

    InitBinaryArchive();
    pipeline_set.Configure([this](const PipelineDesc& d, PipelineSet::Pipeline& out) {
      return MakeGraphicsPipeline(d, out);
    });
    graphics_ready = true;
    return true;
  }

  void FlushPendingClear(Surface& surface) {
    if (!surface.HasPendingClear()) return;
    EndDrawPass();
    EndBlitEncoder();
    @autoreleasepool {
      MTLRenderPassDescriptor* rp = FreshAuxRp();
      if (surface.desc.format == SurfaceFormat::DepthStencil) {
        rp.depthAttachment.texture = surface.texture;
        rp.depthAttachment.loadAction = surface.pending_clear_depth ? MTLLoadActionClear : MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.depthAttachment.clearDepth = surface.clear_depth_val;
        rp.stencilAttachment.texture = surface.texture;
        if (surface.pending_clear_stencil) {
          rp.stencilAttachment.loadAction = MTLLoadActionClear;
          rp.stencilAttachment.storeAction = MTLStoreActionStore;
          rp.stencilAttachment.clearStencil = surface.clear_stencil_val;
        } else if (surface.stencil_is_zero_lazy && use_store_dontcare) {
          rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
          rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
        } else {
          rp.stencilAttachment.loadAction = MTLLoadActionLoad;
          rp.stencilAttachment.storeAction = MTLStoreActionStore;
        }
      } else {
        rp.colorAttachments[0].texture = surface.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(
            surface.clear_color_val[0], surface.clear_color_val[1],
            surface.clear_color_val[2], surface.clear_color_val[3]);
      }
      id<MTLRenderCommandEncoder> enc = [batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
      if (enc) batch.cmd_buf_encoded = true;
      [enc endEncoding];
      ++prof_rp;
      if (surface.desc.format == SurfaceFormat::DepthStencil && surface.pending_clear_stencil) {
        surface.stencil_is_zero_lazy = false;
        surface.has_stencil_data = (surface.clear_stencil_val != 0);
      }
      surface.pending_clear_color = false;
      surface.pending_clear_depth = false;
      surface.pending_clear_stencil = false;
      surface.last_use = batch.sequence;
    }
  }

  bool ResolvePass(Surface& source, Texture& dest, int32_t sample, std::string& evidence) {
    if (!EnsureBuiltInPipelines(evidence)) return false;
    EndDrawPass();
    EndBlitEncoder();
    @autoreleasepool {
      const bool is_depth = (source.desc.format == SurfaceFormat::DepthStencil);
      id<MTLRenderPipelineState> pso = is_depth
          ? (source.desc.samples > 1 ? pso_depth_resolve_ms : pso_depth_resolve_single)
          : pso_sample_resolve;
      MTLRenderPassDescriptor* rp = FreshAuxRp();
      rp.colorAttachments[0].texture = dest.texture;
      rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc = [batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
      if (enc) batch.cmd_buf_encoded = true;
      [enc setRenderPipelineState:pso];
      const NSUInteger rw = dest.texture.width, rh = dest.texture.height;
      [enc setViewport:{0.0, 0.0, double(rw), double(rh), 0.0, 1.0}];
      [enc setScissorRect:{0, 0, rw, rh}];
      [enc setFragmentTexture:source.texture atIndex:0];
      const uint32_t params[2]{uint32_t(sample), source.desc.samples};
      [enc setFragmentBytes:params length:sizeof(params) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
      ++prof_rp;
    }
    return true;
  }

  bool WriteUiTexture(uint32_t key, uint32_t width, uint32_t height, const uint8_t* rgba, std::string& evidence) {
    @autoreleasepool {
      auto& t = ui_textures[key];
      const bool need_new = !t.texture || t.width != width || t.height != height || InFlight(t.last_use);
      if (need_new) {
        if (t.texture && InFlight(t.last_use)) {
          retired_ui_textures.push_back(std::move(t));
        }
        t = UiTexture{};
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:width
                                                                                    height:height
                                                                                 mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        t.texture = [device newTextureWithDescriptor:d];
        if (!t.texture) {
          ui_textures.erase(key);
          return MetalError(evidence, "native-metal-ui-texture-create");
        }
        t.width = width;
        t.height = height;
      }
      [t.texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
                   mipmapLevel:0
                     withBytes:rgba
                   bytesPerRow:width * 4u];
      t.last_use = 0;
      ++ui_texture_uploads;
    }
    return true;
  }

  void EnsureUiWhite(std::string& evidence) {
    if (!ui_textures.contains(0)) {
      const uint8_t white[4]{0xFF, 0xFF, 0xFF, 0xFF};
      WriteUiTexture(0, 1, 1, white, evidence);
    }
  }

  MTLRenderPassDescriptor* FreshAuxRp() {
    if (!rp_aux) rp_aux = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor* c0 = rp_aux.colorAttachments[0];
    c0.texture = nil;
    c0.resolveTexture = nil;
    c0.loadAction = MTLLoadActionDontCare;
    c0.storeAction = MTLStoreActionDontCare;
    rp_aux.depthAttachment.texture = nil;
    rp_aux.depthAttachment.loadAction = MTLLoadActionDontCare;
    rp_aux.depthAttachment.storeAction = MTLStoreActionDontCare;
    rp_aux.stencilAttachment.texture = nil;
    rp_aux.stencilAttachment.loadAction = MTLLoadActionDontCare;
    rp_aux.stencilAttachment.storeAction = MTLStoreActionDontCare;
    return rp_aux;
  }

  void RefreshGammaRampBuffer() {
    if (!gamma_ramp_buf) {
      gamma_ramp_buf = [device newBufferWithLength:4096
                                           options:(MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked)];
      TrackResidency(gamma_ramp_buf);
      gamma_ramp_dirty = true;
    }
    if (!gamma_ramp_dirty && std::fabs(cached_ramp_brightness - present_mode.brightness) <= 1e-5f) {
      return;
    }
    const bool brightness = std::fabs(present_mode.brightness - 0.5f) > 0.001f;
    const double exponent = 1.0 / std::clamp(1.0 + (double(present_mode.brightness) - 0.5) * 1.2, 0.1, 4.0);
    bool is_ident = true;
    for (uint32_t i = 0; i < 256; ++i) {
      const uint32_t linear_val = (i * 1023u + 127u) / 255u;
      for (uint32_t ch = 0; ch < 4; ++ch) {
        const uint32_t v = (ch == 3) ? 0u : gamma[ch * 256 + i];
        const uint32_t out_v = brightness
            ? uint32_t(std::lround(1023.0 * std::pow(std::min(v, 1023u) / 1023.0, exponent)))
            : v;
        cached_gamma_ramp[4 * i + ch] = out_v;
        if (ch < 3 && out_v != linear_val) is_ident = false;
      }
    }
    gamma_is_identity = is_ident;
    cached_ramp_brightness = present_mode.brightness;
    gamma_ramp_dirty = false;
    if (gamma_ramp_buf) {
      std::memcpy([gamma_ramp_buf contents], cached_gamma_ramp.data(), 4096);
    }
  }

  bool ShouldRunMetalFx(uint64_t now_ns) {
    const int mode = naruto_ios_get_metalfx_enabled();  // 0=OFF, 1=MetalFX Spatial
    if (mode != 1) {
      thermal_fx_suspended = false;
      thermal_fx_cool_since_ns = 0;
      return false;
    }
    const int st = naruto_ios_get_thermal_state();  // 0=Nominal, 1=Fair, 2=Serious, 3=Critical
    if (st >= 3) {
      if (!thermal_fx_suspended) {
        std::fprintf(stderr, "[ios_thermal] MetalFX suspended on Critical heat -> 1-pass bilinear\n");
      }
      thermal_fx_suspended = true;
      thermal_fx_cool_since_ns = 0;
      return false;
    }
    if (thermal_fx_suspended) {
      if (thermal_fx_cool_since_ns == 0) thermal_fx_cool_since_ns = now_ns;
      if (now_ns - thermal_fx_cool_since_ns < 5000000000ULL) return false;
      thermal_fx_suspended = false;
      thermal_fx_cool_since_ns = 0;
      std::fprintf(stderr, "[ios_thermal] MetalFX resumed (therm=%d)\n", st);
    }
    return true;
  }

  // Draws RmlUi directly into the STILL-OPEN Present MTLRenderCommandEncoder (ZERO extra load/store!)
  bool DrawUiIntoEncoder(id<MTLRenderCommandEncoder> enc, uint32_t width, uint32_t height,
                         uint64_t seq, std::string& evidence) {
    if (!EnsureBuiltInPipelines(evidence)) return false;
    EnsureUiWhite(evidence);
    const UiFrame& f = ui_frame;
    const size_t vbytes = f.vertices.size() * sizeof(UiVertex);
    const size_t ibytes = f.indices.size() * sizeof(uint16_t);
    const uint32_t ridx = ui_ring_idx++ % 3u;
    const MTLResourceOptions kUiBufOpts = use_upload_wc
        ? (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked)
        : (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked);
    if (!ui_vbuf_ring[ridx] || ui_vbuf_ring[ridx].length < vbytes) {
      const size_t cap = std::max(vbytes, size_t(65536));
      ui_vbuf_ring[ridx] = [device newBufferWithLength:cap options:kUiBufOpts];
    }
    if (!ui_ibuf_ring[ridx] || ui_ibuf_ring[ridx].length < ibytes) {
      const size_t cap = std::max(ibytes, size_t(32768));
      ui_ibuf_ring[ridx] = [device newBufferWithLength:cap options:kUiBufOpts];
    }
    id<MTLBuffer> vbuf = ui_vbuf_ring[ridx];
    id<MTLBuffer> ibuf = ui_ibuf_ring[ridx];
    if (!vbuf || !ibuf) return MetalError(evidence, "native-metal-ui-buffers");
    std::memcpy([vbuf contents], f.vertices.data(), vbytes);
    std::memcpy([ibuf contents], f.indices.data(), ibytes);
    batch.retained_objs.push_back(vbuf);
    batch.retained_objs.push_back(ibuf);

    [enc setRenderPipelineState:pso_ui];
    [enc setViewport:{0.0, 0.0, double(width), double(height), 0.0, 1.0}];
    const float inv_space[2]{1.0f / f.width, 1.0f / f.height};
    [enc setVertexBuffer:vbuf offset:0 atIndex:0];
    [enc setVertexBytes:inv_space length:sizeof(inv_space) atIndex:1];
    [enc setFragmentSamplerState:linear_clamp_sampler atIndex:0];
    const void* bound_tex = nullptr;
    for (const UiDraw& d : f.draws) {
      if (!d.index_count) continue;
      auto it = ui_textures.find(d.texture);
      if (it == ui_textures.end() || !it->second.texture) {
        ++ui_draws_skipped;
        continue;
      }
      std::array<uint32_t, 4> rect{};
      if (!UiScissorPixels(d, f, width, height, rect)) continue;
      [enc setScissorRect:{rect[0], rect[1], rect[2] - rect[0], rect[3] - rect[1]}];
      const void* tptr = (__bridge const void*)it->second.texture;
      if (tptr != bound_tex) {
        [enc setFragmentTexture:it->second.texture atIndex:0];
        bound_tex = tptr;
      }
      [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                      indexCount:d.index_count
                       indexType:MTLIndexTypeUInt16
                     indexBuffer:ibuf
               indexBufferOffset:size_t(d.index_offset) * sizeof(uint16_t)
                   instanceCount:1
                      baseVertex:int32_t(d.vertex_offset)
                    baseInstance:0];
      it->second.last_use = seq;
    }
    ++ui_frames_drawn;
    return true;
  }

  bool EnsureMetalFx(uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h) {
    if (@available(iOS 16.0, *)) {
      if (out_w < in_w || out_h < in_h || out_w > 4096u || out_h > 4096u) return false;
      if (![MTLFXSpatialScalerDescriptor supportsDevice:device]) return false;
      if (fx_scaler && fx_in_w == in_w && fx_in_h == in_h && fx_out_w == out_w && fx_out_h == out_h) {
        return true;
      }
      MTLFXSpatialScalerDescriptor* desc = [MTLFXSpatialScalerDescriptor new];
      desc.inputWidth = in_w;
      desc.inputHeight = in_h;
      desc.outputWidth = out_w;
      desc.outputHeight = out_h;
      desc.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
      desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
      desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
      id<MTLFXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:device];
      if (!scaler) return false;

      MTLTextureDescriptor* in_d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:in_w height:in_h mipmapped:NO];
      in_d.storageMode = MTLStorageModePrivate;
      in_d.usage = scaler.colorTextureUsage | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

      MTLTextureDescriptor* out_d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                       width:out_w height:out_h mipmapped:NO];
      out_d.storageMode = MTLStorageModePrivate;
      out_d.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

      id<MTLTexture> in_t = [device newTextureWithDescriptor:in_d];
      id<MTLTexture> out_t = [device newTextureWithDescriptor:out_d];
      if (!in_t || !out_t) return false;

      if (batch_open) {
        if (fx_scaler) batch.retained_objs.push_back(fx_scaler);
        if (fx_input) batch.retained_objs.push_back(fx_input);
        if (fx_output) batch.retained_objs.push_back(fx_output);
      }
      fx_scaler = scaler;
      fx_input = in_t;
      fx_output = out_t;
      fx_in_w = in_w;
      fx_in_h = in_h;
      fx_out_w = out_w;
      fx_out_h = out_h;
      std::fprintf(stderr, "[ios_metal] MetalFX SpatialScaler active: %ux%u -> %ux%u\n", in_w, in_h, out_w, out_h);
      return true;
    }
    return false;
  }

  void UpdateThermalAndProf(bool used_metalfx) {
    const uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const int therm = naruto_ios_get_thermal_state();

    const int cur_fps_cap = naruto_ios_get_fps_cap_mode();
    const uint32_t eng_pace = naruto_ios_get_engine_pace_rate ? naruto_ios_get_engine_pace_rate() : uint32_t(cur_fps_cap);
    const int eff_target_hz = (cur_fps_cap == 30 && eng_pace <= 35u) ? 30 : 60;
    if (last_present_ns != 0 && now_ns > last_present_ns) {
      const float fms = float(double(now_ns - last_present_ns) * 1e-6);
      if (fms > 1.0f && fms < 250.0f) {
        if (prof_frame_ms.size() < 256u) prof_frame_ms.push_back(fms);
        const float miss_thresh = (eff_target_hz == 30) ? 33.8f : 16.85f;
        if (fms > miss_thresh) ++prof_miss16;
      }
    }
    last_present_ns = now_ns;

    // One-shot 1-frame RP_AUDIT dump during heavy Konoha gameplay (>=1500 draws)
    if (rp_audit_active) {
      rp_audit_active = false;
      rp_audit_done = true;
      std::string line;
      line.reserve(2048);
      for (size_t i = 0; i < rp_audit_log.size(); ++i) {
        if (!line.empty()) line += ' ';
        line += rp_audit_log[i];
        if (line.size() >= 700 || i + 1 == rp_audit_log.size()) {
          std::fprintf(stderr, "[ios_metal][RP_AUDIT] %s\n", line.c_str());
          line.clear();
        }
      }
      rp_audit_log.clear();
      rp_audit_log.shrink_to_fit();
    } else if (rp_audit_enabled && !rp_audit_done && presents >= 240 && frame_draws_count >= 1500u) {
      rp_audit_active = true;
      rp_audit_log.clear();
      rp_audit_log.reserve(160);
    }

    // v23.13: Strictly fixed 60 Hz (no 30Hz/48Hz/120Hz switching)
    frame_draws_count = 0;

    // v21.0 Fast GPU-load EMA (15-frame window) -> catches A19 clock drops immediately even if thermalState==0
    ++pace_frames;
    if (pace_frames >= 15u) {
      const double avg_gpu_ms = (double(frame_gpu_ns.exchange(0, std::memory_order_relaxed)) / 1e6) / double(pace_frames);
      pace_frames = 0;
      if (avg_gpu_ms > 0.1 && avg_gpu_ms < 200.0) {
        ema_gpu_ms = (ema_gpu_ms <= 0.1) ? avg_gpu_ms : (ema_gpu_ms * 0.60 + avg_gpu_ms * 0.40);
      }
    }

    // 4-tier GPU load governor (0=1.00x, 1=0.90x, 2=0.82x, 3=0.72x) targeting rock-solid 60 FPS (<16.6ms)
    if (ema_gpu_ms > 0.1) {
      static constexpr double kUpThresh[3]   = {14.5, 15.6, 16.3};
      static constexpr double kDownThresh[3] = {11.2, 12.4, 13.2};
      static constexpr uint64_t kUpHoldNs[3] = {900000000ULL, 1000000000ULL, 1200000000ULL};
      if (gpu_load_tier < 3 && ema_gpu_ms > kUpThresh[gpu_load_tier]) {
        tier_down_since_ns = 0;
        if (tier_up_since_ns == 0) tier_up_since_ns = now_ns;
        if (now_ns - tier_up_since_ns >= kUpHoldNs[gpu_load_tier]) {
          const int prev_t = gpu_load_tier;
          gpu_load_tier = std::min(3, gpu_load_tier + ((ema_gpu_ms > 19.5 && gpu_load_tier == 0) ? 2 : 1));
          tier_up_since_ns = 0;
          std::fprintf(stderr, "[ios_metal][GOV] loadTier %d -> %d (emaGpu=%.1fms, t=%d)\n", prev_t, gpu_load_tier, ema_gpu_ms, therm);
        }
      } else if (gpu_load_tier > 0 && ema_gpu_ms < kDownThresh[gpu_load_tier - 1]) {
        tier_up_since_ns = 0;
        if (tier_down_since_ns == 0) tier_down_since_ns = now_ns;
        if (now_ns - tier_down_since_ns >= 3500000000ULL) {
          const int prev_t = gpu_load_tier;
          --gpu_load_tier;
          tier_down_since_ns = 0;
          std::fprintf(stderr, "[ios_metal][GOV] loadTier %d -> %d (emaGpu=%.1fms, t=%d)\n", prev_t, gpu_load_tier, ema_gpu_ms, therm);
        }
      } else {
        tier_up_since_ns = 0;
        tier_down_since_ns = 0;
      }
    }

    const int eff_tier = std::max(therm, gpu_load_tier);
    cached_eff_tier = eff_tier;

    // Adaptive DisplayLink latency: 1.0f when cool (crisp input), 2.0f under load (smooth 60 FPS cushion)
    const int want_lat = (eff_tier == 0) ? 1 : 2;
    if (want_lat != dl_latency_level) {
      dl_latency_level = want_lat;
      if (@available(iOS 17.0, *)) {
        if (display_link_host) [(NarutoMetalDisplayLinkHost*)display_link_host setPreferredLatency:float(want_lat)];
      }
    }

    // Anisotropic filtering cap driven by eff_tier
    static int af_enabled = -1;
    if (af_enabled < 0) {
      const char* v = std::getenv("NARUTO_IOS_THERMAL_AF");
      af_enabled = (v && v[0] == '0') ? 0 : 1;
    }
    if (!af_enabled) {
      thermal_aniso_cap = max_af_base;
    } else if (therm >= 3) {
      thermal_aniso_cap = 1.0f;
    } else {
      thermal_aniso_cap = (eff_tier <= 0) ? max_af_base
                        : (eff_tier == 1) ? std::min(max_af_base, 4.0f)
                                          : std::min(max_af_base, 2.0f);
    }

    // v23.13: 48Hz fallback removed completely — hard fixed 60 Hz

    if (prof_win_start_ns == 0) {
      prof_win_start_ns = now_ns;
      return;
    }
    ++prof_frames;
    if (prof_frames < 120u && (now_ns - prof_win_start_ns) < 3000000000ULL) return;
    const double dt_s = double(now_ns - prof_win_start_ns) / 1e9;
    if (dt_s > 0.05 && prof_frames > 0) {
      const double inv = 1.0 / double(prof_frames);
      const double fps = double(prof_frames) / dt_s;
      const uint32_t pso_n = prof_pso_new.exchange(0, std::memory_order_relaxed);
      const double gpu_ms = (double(prof_gpu_ns.exchange(0, std::memory_order_relaxed)) / 1e6) * inv;
      float p95_ms = float(1000.0 / fps);
      if (!prof_frame_ms.empty()) {
        std::sort(prof_frame_ms.begin(), prof_frame_ms.end());
        p95_ms = prof_frame_ms[size_t(prof_frame_ms.size() * 95 / 100)];
      }
      const double miss16_pct = prof_miss16 * inv * 100.0;
      double cpu_pct = 0.0;
      struct rusage ru{};
      if (getrusage(RUSAGE_SELF, &ru) == 0) {
        const double cur_cpu = double(ru.ru_utime.tv_sec) + double(ru.ru_utime.tv_usec) * 1e-6 +
                               double(ru.ru_stime.tv_sec) + double(ru.ru_stime.tv_usec) * 1e-6;
        if (prev_cpu_s > 0.0 && cur_cpu >= prev_cpu_s) cpu_pct = ((cur_cpu - prev_cpu_s) / dt_s) * 100.0;
        prev_cpu_s = cur_cpu;
      }
      // Sample top-3 threads by instantaneous Mach CPU usage (zero steady-state overhead)
      char top_thr[96] = "-";
      {
        thread_act_array_t tlist = nullptr;
        mach_msg_type_number_t tcnt = 0;
        if (task_threads(mach_task_self(), &tlist, &tcnt) == KERN_SUCCESS && tlist && tcnt > 0) {
          struct TUse { int pct; uint32_t id; };
          std::array<TUse, 3> best{{{-1, 0}, {-1, 0}, {-1, 0}}};
          for (mach_msg_type_number_t ti = 0; ti < tcnt; ++ti) {
            thread_basic_info_data_t bi{};
            mach_msg_type_number_t bic = THREAD_BASIC_INFO_COUNT;
            if (thread_info(tlist[ti], THREAD_BASIC_INFO, reinterpret_cast<thread_info_t>(&bi), &bic) == KERN_SUCCESS) {
              const int pct = (bi.cpu_usage * 100) / TH_USAGE_SCALE;
              if (pct > best[2].pct) {
                best[2] = {pct, uint32_t(ti)};
                if (best[2].pct > best[1].pct) std::swap(best[2], best[1]);
                if (best[1].pct > best[0].pct) std::swap(best[1], best[0]);
              }
            }
            mach_port_deallocate(mach_task_self(), tlist[ti]);
          }
          vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(tlist), sizeof(thread_t) * tcnt);
          if (best[0].pct >= 0) {
            std::snprintf(top_thr, sizeof(top_thr), "%d/%d/%d%%",
                          std::max(0, best[0].pct), std::max(0, best[1].pct), std::max(0, best[2].pct));
          }
        }
      }
      const unsigned long long avail_mb = static_cast<unsigned long long>(os_proc_available_memory() >> 20);
      std::fprintf(stderr,
                   "[ios_mtl_prof] fps=%.1f (p95=%.1fms m16=%.0f%% gpu=%.1fms hz=%d tier=%d cpu=%.0f%%(%s) mem=%lluMB) | "
                   "rp=%.1f draws=%.0f(dead=%.0f) res=%.1f(in=%.1f,lazy=%.1f,swap=%.1f,cow=%.1f) clr=%.1f kick=%.1f | "
                   "texUp=%.1f(dedup=%.1f,priv=%.1f,hMB=%.2f) bufUp=%.1f cKB=%.0f | "
                   "prn=%.1f/%.1f stSkip=%.1f shRR=%.1f disc=%.1f | cSkip=vs%.0f/ps%.0f/sh%.0f zc=%.0f%% | "
                   "psoNew=%u mfx=%s(t=%d) dd=%d wide=%d lat=%d\n",
                   fps, p95_ms, miss16_pct, gpu_ms, eff_target_hz, eff_tier, cpu_pct, top_thr, avail_mb,
                   prof_rp * inv, prof_draws * inv, prof_dead_draws * inv, prof_resolves * inv, prof_inline_res * inv,
                   prof_lazy_res * inv, prof_swap_res * inv, prof_cow_mat * inv, prof_clears * inv, prof_kicks * inv,
                   prof_tex_up * inv, prof_tex_dedup * inv, prof_priv_tex * inv, (double(prof_hash_bytes) / 1048576.0) * inv,
                   prof_buf_up * inv, (double(prof_const_bytes) / 1024.0) * inv,
                   prof_pruned_d * inv, prof_pruned_c * inv, prof_sten_skip * inv, prof_sh_half * inv, prof_discard * inv,
                   prof_vs_skip * inv, prof_ps_skip * inv, prof_sh_skip * inv, prof_zc_stage * inv * 100.0,
                   pso_n, used_metalfx ? "ON" : "OFF", therm,
                   naruto_ios_get_draw_dist_mode(), naruto_ios_get_wide_mode(), dl_latency_level);
      if (archive_added.load(std::memory_order_relaxed) != archive_saved.load(std::memory_order_relaxed) && pso_n == 0) {
        SaveBinaryArchiveAsync();
      }
#if defined(NARUTO_IOS_PGO_GENERATE)
      if ((now_ns - last_pgo_flush_ns) >= 45000000000ULL) {
        last_pgo_flush_ns = now_ns;
        int rc = __llvm_profile_write_file();
        std::fprintf(stderr, "[ios_pgo] Periodic profile checkpoint written (rc=%d)\n", rc);
      }
#endif
    }
    prof_win_start_ns = now_ns;
    prof_frames = prof_rp = prof_draws = prof_resolves = prof_clears = 0;
    prof_tex_up = prof_buf_up = prof_kept_d = prof_kept_c = 0;
    prof_zc_stage = prof_fp16_res = prof_priv_tex = prof_kicks = prof_discard = 0;
    prof_afbc_promote = prof_vs_skip = prof_ps_skip = prof_sh_skip = 0;
    prof_tex_dedup = prof_lazy_res = prof_swap_res = prof_cow_mat = prof_sh_half = prof_sh_half_draws = 0;
    prof_pruned_d = prof_pruned_c = prof_reordered = prof_inline_res = prof_sten_skip = 0;
    prof_dead_draws = prof_miss16 = 0;
    prof_const_bytes = prof_hash_bytes = 0;
    prof_frame_ms.clear();
  }

  static void LifecycleDrainCb(void* ctx) {
    auto* s = static_cast<State*>(ctx);
    if (!s || !s->completion) return;
    const uint64_t last = s->next_sequence - 1;
    if (last > 0) s->completion->WaitFor(last, std::chrono::milliseconds(500));
    s->SaveBinaryArchive();
    std::fprintf(stderr, "[ios_metal] Lifecycle GPU drain done (seq=%llu)\n", (unsigned long long)last);
  }
};

Backend::Backend(std::shared_ptr<FailureChannel> failures) : state_(std::make_unique<State>()) {
  state_->failures = std::move(failures);
}

Backend::~Backend() {
  std::string evidence;
  if (!Shutdown(evidence)) ExitUnreleased("native-metal-backend-destructor", evidence);
}

bool Backend::Initialize(std::string& evidence, const RenderMode& mode) {
  auto fail = [&](const char* op) {
    evidence = fmt::format("{{\"operation\":\"{}\",\"backend\":\"Metal\",\"readiness_criteria_met\":false}}", op);
    return false;
  };
  if (state_->device) return fail("duplicate-native-metal-init");
  if (const char* reason = RenderModeError(mode)) return fail(reason);

  @autoreleasepool {
    state_->device = MTLCreateSystemDefaultDevice();
    if (!state_->device) return fail("native-metal-device-unavailable");
    if (@available(iOS 16.4, *)) {
      if ([state_->device respondsToSelector:@selector(supportsBCTextureCompression)]) {
        state_->supports_bc = ([state_->device supportsBCTextureCompression] == YES);
      }
    }
    state_->queue = [state_->device newCommandQueueWithMaxCommandBufferCount:64];
    if (!state_->queue) return fail("native-metal-queue-unavailable");
    {
      const char* env_ucb = std::getenv("NARUTO_IOS_UNRETAINED_CB");
      state_->use_unretained_cb = !(env_ucb && env_ucb[0] == '0');
      const char* env_pt = std::getenv("NARUTO_IOS_PRIVATE_TEX");
      state_->use_private_tex = !(env_pt && env_pt[0] == '0');
      const char* env_fr = std::getenv("NARUTO_IOS_FP16_MSAA_RESOLVE");
      state_->use_fp16_msaa_resolve = !(env_fr && env_fr[0] == '0');
      const char* env_l60 = std::getenv("NARUTO_IOS_LOCK_60HZ");
      state_->use_lock_60hz = !(env_l60 && env_l60[0] == '0');
      const char* env_lt = std::getenv("NARUTO_IOS_LOSSLESS_TEX");
      state_->use_lossless_tex = !(env_lt && env_lt[0] == '0');
      const char* env_rh = std::getenv("NARUTO_IOS_RT_HEAP");
      state_->use_rt_heap = !(env_rh && env_rh[0] == '0');
      const char* env_afbc = std::getenv("NARUTO_IOS_LAZY_AFBC");
      state_->use_lazy_afbc = (env_afbc && env_afbc[0] == '1');  // OFF by default (use_lossless_tex handles AFBC)
      const char* env_imp = std::getenv("NARUTO_IOS_IMP_CACHE");
      state_->use_imp_cache = !(env_imp && env_imp[0] == '0');
      const char* env_td = std::getenv("NARUTO_IOS_TEX_DEDUP");
      state_->use_tex_dedup = !(env_td && env_td[0] == '0');
      const char* env_lr = std::getenv("NARUTO_IOS_LAZY_RESOLVE");
      state_->use_lazy_resolve = !(env_lr && env_lr[0] == '0');
      const char* env_sr = std::getenv("NARUTO_IOS_SWAP_RESOLVE");
      state_->use_swap_resolve = !(env_sr && env_sr[0] == '0');
      const char* env_rpa = std::getenv("NARUTO_IOS_RP_AUDIT");
      state_->rp_audit_enabled = !(env_rpa && env_rpa[0] == '0');
      const char* env_ld = std::getenv("NARUTO_IOS_LATE_DRAWABLE");
      state_->use_late_drawable = !(env_ld && env_ld[0] == '0');
      const char* env_tm = std::getenv("NARUTO_IOS_THERMAL_MIP");
      state_->use_thermal_mip = !(env_tm && env_tm[0] == '0');
      const char* env_wc = std::getenv("NARUTO_IOS_UPLOAD_WC");
      state_->use_upload_wc = !(env_wc && env_wc[0] == '0');
      const char* env_sc = std::getenv("NARUTO_IOS_SMART_CONST");
      state_->use_smart_const = !(env_sc && env_sc[0] == '0');
      const char* env_dc = std::getenv("NARUTO_IOS_STORE_DONTCARE");
      state_->use_store_dontcare = !(env_dc && env_dc[0] == '0');
      const char* env_dp = std::getenv("NARUTO_IOS_DEFERRED_PASS");
      state_->use_deferred_pass = (env_dp && env_dp[0] == '1');
      const char* env_imr = std::getenv("NARUTO_IOS_INLINE_MSAA_RESOLVE");
      state_->use_inline_msaa_resolve = !(env_imr && env_imr[0] == '0');
      const char* env_of = std::getenv("NARUTO_IOS_OPAQUE_FIRST");
      state_->use_opaque_first = !(env_of && env_of[0] == '0');
      const char* env_dl = std::getenv("NARUTO_IOS_DISPLAYLINK");
      state_->use_displaylink = (env_dl && env_dl[0] == '1');
      const char* env_tc = std::getenv("NARUTO_IOS_TRIM_CONST");
      state_->use_trim_const = !(env_tc && env_tc[0] == '0');
      const char* env_cd = std::getenv("NARUTO_IOS_CULL_DEAD_DRAWS");
      state_->use_cull_dead_draws = !(env_cd && env_cd[0] == '0');
      const char* env_sh = std::getenv("NARUTO_IOS_SHADOW_HALFRATE");
      if (env_sh && env_sh[0]) state_->use_shadow_halfrate = int(std::strtol(env_sh, nullptr, 10));
      else state_->use_shadow_halfrate = 0;
      const char* env_srr = std::getenv("NARUTO_IOS_SHADOW_RR");
      state_->use_shadow_rr = !(env_srr && env_srr[0] == '0');
      const char* env_aux = std::getenv("NARUTO_IOS_AUX_RT_SCALE");
      state_->use_aux_rt_scale = !(env_aux && env_aux[0] == '0');
      if (const char* env_auxs = std::getenv("NARUTO_IOS_AUX_SCALE"); env_auxs && env_auxs[0]) {
        state_->aux_rt_scale = std::clamp(float(std::strtod(env_auxs, nullptr)), 0.5f, 1.0f);
      } else {
        state_->aux_rt_scale = 0.5f;
      }
      const char* env_dlod = std::getenv("NARUTO_IOS_DISTANT_LOD");
      state_->use_distant_lod = !(env_dlod && env_dlod[0] == '0');
      const char* env_shs = std::getenv("NARUTO_IOS_SHADOW_SCALE");
      if (env_shs && env_shs[0]) {
        state_->shadow_rt_scale = std::clamp(float(std::strtod(env_shs, nullptr)), 0.5f, 1.0f);
      } else {
        state_->shadow_rt_scale = 0.5f;
      }
      if (const char* env_bs = std::getenv("NARUTO_IOS_DEPTH_BIAS_SCALE"); env_bs && env_bs[0]) {
        state_->depth_bias_scale = std::clamp(float(std::strtod(env_bs, nullptr)), -100.0f, 100.0f);
      }
      if (const char* env_ss = std::getenv("NARUTO_IOS_DEPTH_SLOPE_SCALE"); env_ss && env_ss[0]) {
        state_->depth_slope_scale = std::clamp(float(std::strtod(env_ss, nullptr)), -100.0f, 100.0f);
      }
      if (const char* env_bc = std::getenv("NARUTO_IOS_DEPTH_BIAS_CLAMP"); env_bc && env_bc[0]) {
        const float bc_val = float(std::strtod(env_bc, nullptr));
        if (std::isfinite(bc_val)) state_->depth_bias_clamp = bc_val;
      }
      if (const char* env_dc2 = std::getenv("NARUTO_IOS_DEPTH_CLAMP"); env_dc2 && env_dc2[0]) {
        state_->depth_clamp_mode = int(std::clamp<long>(std::strtol(env_dc2, nullptr, 10), 0L, 3L));
      }

      const char* env_af = std::getenv("NARUTO_IOS_MAX_AF");
      if (env_af && env_af[0]) state_->max_af_base = std::clamp(float(std::strtod(env_af, nullptr)), 1.0f, 16.0f);
      state_->thermal_aniso_cap = state_->max_af_base;
      state_->cached_eff_tier = naruto_ios_get_thermal_state();
      const char* env_d1 = std::getenv("NARUTO_IOS_DIAG_1X1_TEX");
      state_->diag_1x1_tex = (env_d1 && env_d1[0] == '1');
      const char* env_dn = std::getenv("NARUTO_IOS_DIAG_NULL_PS");
      state_->diag_null_ps = (env_dn && env_dn[0] == '1');
      const char* env_ds = std::getenv("NARUTO_IOS_DIAG_SKIP_DRAW");
      state_->diag_skip_draw = (env_ds && env_ds[0] == '1');
      if (const char* env_kick = std::getenv("NARUTO_IOS_MIDFRAME_KICK"); env_kick && env_kick[0]) {
        long v = std::strtol(env_kick, nullptr, 10);
        state_->midframe_kick_draws = (v <= 0) ? 0u : static_cast<uint32_t>(std::min<long>(v, 4096));
      }
      if (const char* env_mpk = std::getenv("NARUTO_IOS_MIDPASS_KICK"); env_mpk && env_mpk[0]) {
        long v = std::strtol(env_mpk, nullptr, 10);
        state_->midpass_kick_draws = (v <= 0) ? 0u : static_cast<uint32_t>(std::min<long>(v, 4096));
      }
    }
    if (@available(iOS 18.0, *)) {
      const char* env_rset = std::getenv("NARUTO_IOS_RESIDENCY_SET");
      if (!env_rset || env_rset[0] != '0') {
        MTLResidencySetDescriptor* rdesc = [MTLResidencySetDescriptor new];
        rdesc.label = @"NarutoResidencySet";
        rdesc.initialCapacity = 512;
        NSError* rerr = nil;
        state_->residency_set = [state_->device newResidencySetWithDescriptor:rdesc error:&rerr];
        if (state_->residency_set) {
          [state_->residency_set commit];
          [state_->queue addResidencySet:state_->residency_set];
          state_->has_residency_set = true;
        } else {
          std::fprintf(stderr, "[ios_metal][WARN] MTLResidencySet unavailable: %s\n",
                       rerr ? rerr.localizedDescription.UTF8String : "unknown");
        }
      }
    }

    if (state_->use_rt_heap) {
      MTLHeapDescriptor* hd = [MTLHeapDescriptor new];
      hd.type = MTLHeapTypeAutomatic;
      hd.storageMode = MTLStorageModePrivate;
      hd.cpuCacheMode = MTLCPUCacheModeDefaultCache;
      hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
      hd.size = size_t(48) << 20;
      state_->rt_heap = [state_->device newHeapWithDescriptor:hd];
      if (state_->rt_heap && state_->has_residency_set) {
        if (@available(iOS 18.0, *)) {
          [state_->residency_set addAllocation:state_->rt_heap];
          state_->residency_dirty = true;
        }
      }
    }

    // Locate precompiled NarutoShaders.metallib inside the app bundle
    std::vector<std::string> candidates;
    char exe_path[1024]{};
    uint32_t exe_sz = sizeof(exe_path);
    if (_NSGetExecutablePath(exe_path, &exe_sz) == 0) {
      if (char* slash = std::strrchr(exe_path, '/')) {
        *slash = '\0';
        candidates.push_back(std::string(exe_path) + "/NarutoShaders.metallib");
        candidates.push_back(std::string(exe_path) + "/Frameworks/NarutoShaders.metallib");
      }
    }
    if (NSString* res_path = [[NSBundle mainBundle] pathForResource:@"NarutoShaders" ofType:@"metallib"]) {
      candidates.push_back(res_path.UTF8String);
    }

    NSError* err = nil;
    for (const auto& path : candidates) {
      if (!std::filesystem::exists(path)) continue;
      NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
      state_->library = [state_->device newLibraryWithURL:url error:&err];
      if (state_->library) {
        std::fprintf(stderr, "[ios_metal] Loaded shader library: %s (%lu functions)\n",
                     path.c_str(), (unsigned long)state_->library.functionNames.count);
        break;
      }
      std::fprintf(stderr, "[ios_metal][WARN] Failed loading %s: %s\n",
                   path.c_str(), err ? err.localizedDescription.UTF8String : "unknown");
    }
    if (!state_->library) return fail("native-metal-metallib-missing");

    // Create default samplers (with supportArgumentBuffers=YES!)
    {
      MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
      sd.supportArgumentBuffers = YES;
      sd.minFilter = MTLSamplerMinMagFilterNearest;
      sd.magFilter = MTLSamplerMinMagFilterNearest;
      sd.mipFilter = MTLSamplerMipFilterNearest;
      sd.lodMinClamp = 0.0f;
      sd.lodMaxClamp = FLT_MAX;
      state_->default_sampler = [state_->device newSamplerStateWithDescriptor:sd];
      state_->default_sampler_id = state_->default_sampler.gpuResourceID;

      MTLSamplerDescriptor* ld = [MTLSamplerDescriptor new];
      ld.supportArgumentBuffers = YES;
      ld.minFilter = MTLSamplerMinMagFilterLinear;
      ld.magFilter = MTLSamplerMinMagFilterLinear;
      ld.mipFilter = MTLSamplerMipFilterNearest;
      ld.sAddressMode = MTLSamplerAddressModeClampToEdge;
      ld.tAddressMode = MTLSamplerAddressModeClampToEdge;
      ld.rAddressMode = MTLSamplerAddressModeClampToEdge;
      state_->linear_clamp_sampler = [state_->device newSamplerStateWithDescriptor:ld];
    }

    // Create 1x1 zero fallback textures (2D, 3D, Cube) for unbound argument buffer slots
    const uint8_t zero_px[4]{0, 0, 0, 0};
    for (unsigned i = 0; i < 3; ++i) {
      MTLTextureDescriptor* td = [MTLTextureDescriptor new];
      td.pixelFormat = MTLPixelFormatRGBA8Unorm;
      td.width = 1;
      td.height = 1;
      td.depth = 1;
      td.mipmapLevelCount = 1;
      td.arrayLength = 1;
      td.storageMode = MTLStorageModeShared;
      td.usage = MTLTextureUsageShaderRead;
      td.textureType = (i == 0) ? MTLTextureType2D : (i == 1) ? MTLTextureType3D : MTLTextureTypeCube;
      id<MTLTexture> tex = [state_->device newTextureWithDescriptor:td];
      if (!tex) return fail("native-metal-fallback-texture");
      if (i == 2) {
        for (NSUInteger face = 0; face < 6; ++face) {
          [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:face
                   withBytes:zero_px bytesPerRow:4 bytesPerImage:4];
        }
      } else if (i == 1) {
        [tex replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:0
                 withBytes:zero_px bytesPerRow:4 bytesPerImage:4];
      } else {
        [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero_px bytesPerRow:4];
      }
      state_->fallback_tex[i] = tex;
      state_->fallback_tex_id[i] = tex.gpuResourceID;
      state_->TrackResidency(tex);
    }
    for (unsigned i = 0; i < 32; ++i) {
      state_->default_set0_ids[i] = state_->fallback_tex_id[0];
      state_->default_set1_ids[i] = state_->fallback_tex_id[1];
      state_->default_set2_ids[i] = state_->fallback_tex_id[2];
      state_->default_set3_ids[i] = state_->default_sampler_id;
    }
    state_->static_fallback_arg_buf = [state_->device newBufferWithLength:1024
        options:(MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked)];
    if (!state_->static_fallback_arg_buf) return fail("native-metal-fallback-argbuf");
    {
      auto* dst = static_cast<uint8_t*>([state_->static_fallback_arg_buf contents]);
      std::memcpy(dst + 0,   state_->default_set1_ids.data(), 256);
      std::memcpy(dst + 256, state_->default_set2_ids.data(), 256);
      std::memcpy(dst + 512, state_->default_set0_ids.data(), 256);
      std::memcpy(dst + 768, state_->default_set3_ids.data(), 256);
      state_->TrackResidency(state_->static_fallback_arg_buf);
    }

    state_->render_mode = mode;
    for (unsigned i = 0; i < 256; ++i) {
      state_->gamma[i] = state_->gamma[256 + i] = state_->gamma[512 + i] = uint16_t((i * 1023 + 127) / 255);
    }
    state_->gamma_ramp_dirty = true;
    const char* env_msaa_raw = std::getenv("NARUTO_IOS_MSAA");
    const bool has_env_msaa = (env_msaa_raw && env_msaa_raw[0]);
    const int ios_msaa = naruto_ios_get_msaa_mode();
    const uint32_t eff_msaa_req = ((has_env_msaa || mode.msaa_samples == 0) && ios_msaa > 0)
        ? uint32_t(ios_msaa) : mode.msaa_samples;
    if (eff_msaa_req == 1u) {
      state_->eff_msaa_cap = 1u;
    } else {
      state_->eff_msaa_cap = SupportedSamples(eff_msaa_req, [&](uint32_t samples) {
        return [state_->device supportsTextureSampleCount:samples] == YES;
      });
    }
    state_->render_mode.msaa_samples = state_->eff_msaa_cap;
    state_->pipeline_msaa.store(state_->eff_msaa_cap, std::memory_order_relaxed);

    state_->completion = std::make_unique<MetalCompletion>(state_->failures);
    naruto_ios_gpu_register_idle_fn(&State::LifecycleDrainCb, state_.get());

    // Readiness ping
    const uint64_t signal = state_->next_sequence;
    id<MTLCommandBuffer> ping = [state_->queue commandBuffer];
    const char* reason = nullptr;
    if (!ping || !state_->SubmitCommandBuffer(ping, signal, reason)) {
      return fail(reason ? reason : "native-metal-readiness-submit");
    }
    if (!state_->completion->WaitFor(signal, kWaitBudget)) return fail("native-metal-readiness-wait");
    state_->pending_sequence = 0;

    state_->epoch = AllocateEngineEpoch();
    if (state_->epoch == 0) return fail("native-owner-epoch-exhausted");
    state_->owner_thread = rex::thread::current_thread_system_id();
    state_->ready = true;
    g_ios_metal_backend_active.store(1, std::memory_order_release);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    const std::string dev_name = state_->device.name ? state_->device.name.UTF8String : "Apple GPU";
    const int has_rset = state_->has_residency_set ? 1 : 0;
#if defined(NARUTO_IOS_PGO_GENERATE)
    constexpr int kPgoGenActive = 1;
#else
    constexpr int kPgoGenActive = 0;
#endif
    std::fprintf(stderr, "[ios_metal] Native Metal 3 v23.19 DRAW-DIST+30HZ-LOCK+MIDPASS-KICK+LOSSLESS-AFBC READY on %s (msaa=%u(cap=%u), dd=%d, fpsCap=%d, shScale=%.2f, auxScale=%.2f, shRR=%d, dLod=%d, lossless=%d, rtHeap=%d, bias=%.2f, slope=%.2f, dClamp=%d, bc=%d, rset=%d, swapRes=%d, kick=%u/mp%u, lock60=%d, maxAf=%.0f, defPass=%d, texDedup=%d, lazyRes=%d, lateDraw=%d, thermMip=%d, pgoGen=%d)\n",
                 dev_name.c_str(), state_->render_mode.msaa_samples, state_->eff_msaa_cap,
                 naruto_ios_get_draw_dist_mode(), naruto_ios_get_fps_cap_mode(), state_->shadow_rt_scale,
                 state_->use_aux_rt_scale ? state_->aux_rt_scale : 1.0f,
                 state_->use_shadow_rr ? 1 : 0, state_->use_distant_lod ? 1 : 0,
                 state_->use_lossless_tex ? 1 : 0, state_->rt_heap ? 1 : 0,
                 state_->depth_bias_scale, state_->depth_slope_scale, state_->depth_clamp_mode,
                 state_->supports_bc ? 1 : 0, has_rset, state_->use_swap_resolve ? 1 : 0,
                 state_->midframe_kick_draws, state_->midpass_kick_draws, state_->use_lock_60hz ? 1 : 0,
                 state_->max_af_base, state_->use_deferred_pass ? 1 : 0,
                 state_->use_tex_dedup ? 1 : 0,
                 state_->use_lazy_resolve ? 1 : 0, state_->use_late_drawable ? 1 : 0,
                 state_->use_thermal_mip ? 1 : 0, kPgoGenActive);
    evidence = fmt::format("{{\"backend\":\"Native/Metal3\",\"device_name\":\"{}\",\"msaa_samples\":{},"
                           "\"argument_buffers_tier\":{},\"readiness_criteria_met\":true}}",
                           JsonText(dev_name), state_->render_mode.msaa_samples,
                           long(state_->device.argumentBuffersSupport));
    return true;
  }
}

std::string Backend::DeviceName() const {
  return (state_->device && state_->device.name) ? std::string(state_->device.name.UTF8String) : std::string();
}

bool Backend::Shutdown(std::string& evidence) {
  if (state_->frontend.active()) {
    evidence = "{\"released\":false,\"reason\":\"frontend-session-still-retained\"}";
    return false;
  }
  if (state_->ready && state_->owner_thread != rex::thread::current_thread_system_id()) {
    evidence = "{\"released\":false,\"reason\":\"native-owner-thread\"}";
    return false;
  }
  if (state_->unproved_execution) {
    evidence = "{\"released\":false,\"reason\":\"executed-work-without-completion-marker\"}";
    return false;
  }
  state_->pipeline_set.Stop();
  if (state_->archive_save_queue) {
    dispatch_sync(state_->archive_save_queue, ^{});
  }
  state_->SaveBinaryArchive();
  state_->archive_save_queue = nil;
  if (state_->completion) {
    const uint64_t submitted = state_->next_sequence - 1;
    if (state_->completion->Completed() < submitted &&
        !state_->completion->WaitFor(submitted, kWaitBudget)) {
      evidence = "{\"released\":false,\"reason\":\"native-metal-completion-timeout\"}";
      return false;
    }
  }
  naruto_ios_gpu_register_idle_fn(nullptr, nullptr);
  state_->EndDrawPass();
  state_->EndBlitEncoder();
  state_->EndPreBlitEncoder();
  state_->batch_open = false;
  state_->batch = State::Batch{};
  g_ios_metal_backend_active.store(0, std::memory_order_release);
  state_->batches_in_flight.clear();
  state_->free_batches.clear();
  state_->free_pages.clear();
  state_->rp_draw = nil;
  state_->rp_aux = nil;
  state_->gamma_ramp_buf = nil;
  state_->static_fallback_arg_buf = nil;
  state_->ClearRtPool();
  state_->retired_surfaces.clear();
  state_->retired_textures.clear();
  state_->retired_sampled.clear();
  state_->retired_buffers.clear();
  state_->retired_ui_textures.clear();
  state_->surfaces.clear();
  state_->textures.clear();
  state_->sampled.clear();
  state_->buffers.clear();
  state_->ui_textures.clear();
  state_->pipelines.clear();
  state_->last_pso_key = 0;
  state_->last_pso_ptr = nullptr;
  state_->has_last_sampler = false;
  state_->has_borrowed_stage = false;
  state_->pipeline_set.Clear();
  for (unsigned i = 0; i < 3; ++i) {
    state_->ui_vbuf_ring[i] = nil;
    state_->ui_ibuf_ring[i] = nil;
  }
  if (@available(iOS 18.0, *)) {
    if (state_->residency_set) {
      if (state_->rt_heap) [state_->residency_set removeAllocation:state_->rt_heap];
      if (state_->queue) [state_->queue removeResidencySet:state_->residency_set];
      state_->residency_set = nil;
    }
  }
  state_->rt_heap = nil;
  state_->has_residency_set = false;
  state_->residency_dirty = false;
  if (state_->fixed_60hz_pin) {
    [state_->fixed_60hz_pin invalidate];
    state_->fixed_60hz_pin = nil;
  }
  if (@available(iOS 17.0, *)) {
    if (state_->display_link_host) {
      [(NarutoMetalDisplayLinkHost*)state_->display_link_host invalidate];
      state_->display_link_host = nil;
    }
  }
  state_->fx_scaler = nil;
  state_->fx_input = nil;
  state_->fx_output = nil;
  state_->metal_layer = nil;
  state_->library = nil;
  state_->queue = nil;
  state_->device = nil;
  state_->ready = false;
  state_->owner_thread = 0;
  state_->epoch = 0;
  evidence = "{\"released\":true,\"backend\":\"Native/Metal3\"}";
  return true;
}

bool Backend::InitializeFrontend(uint64_t generation, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id() ||
      state_->operation_poisoned || state_->pending_sequence || state_->unproved_execution ||
      !state_->frontend.Initialize(generation)) {
    evidence = "{\"reason\":\"frontend-not-cold-or-duplicate\"}";
    return false;
  }
  return VerifyFrontend(generation, evidence);
}

bool Backend::VerifyFrontend(uint64_t generation, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id() || !state_->device) {
    evidence = "{\"reason\":\"frontend-generation-idle-or-device-unproved\"}";
    return false;
  }
  if (!state_->frontend.Matches(generation) || state_->frontend.CanConsume() ||
      state_->operation_poisoned || state_->pending_sequence || state_->unproved_execution) {
    evidence = "{\"reason\":\"frontend-generation-idle-or-device-unproved\"}";
    return false;
  }
  evidence = FrontendReadyEvidence(generation, state_->epoch, rex::thread::current_thread_system_id());
  return true;
}

bool Backend::ReleaseFrontend(uint64_t generation, std::string& evidence) {
  if (!VerifyFrontend(generation, evidence) || !state_->frontend.Release(generation)) return false;
  evidence = FrontendReleasedEvidence(generation);
  return true;
}

bool Backend::CreateSurface(const SurfaceDesc& guest, std::string& evidence) {
  SurfaceDesc desc = state_->render_mode.Host(guest);
  if (state_->eff_msaa_cap > 0u && desc.samples > state_->eff_msaa_cap) desc.samples = state_->eff_msaa_cap;
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id() || state_->operation_poisoned)
    return MetalError(evidence, "native-surface-owner-or-state");
  if (!desc.key || !desc.width || !desc.height || desc.width > 8192 || desc.height > 8192)
    return MetalError(evidence, "native-surface-description");
  if (state_->surfaces.count(desc.key)) return MetalError(evidence, "native-surface-key-live");
  if (desc.samples != 1 && desc.samples != 2 && desc.samples != 4 && desc.samples != 8)
    return MetalError(evidence, "native-surface-samples");

  @autoreleasepool {
    const bool depth = (desc.format == SurfaceFormat::DepthStencil);
    MTLTextureDescriptor* td = [MTLTextureDescriptor new];
    td.textureType = (desc.samples > 1) ? MTLTextureType2DMultisample : MTLTextureType2D;
    td.pixelFormat = depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatRGBA8Unorm;
    float aux_scale = 1.0f;
    uint32_t tex_w = desc.width;
    uint32_t tex_h = desc.height;
    if (state_->shadow_rt_scale < 0.99f && IsSquareShadowSize(guest.width, guest.height)) {
      aux_scale = state_->shadow_rt_scale;
      tex_w = std::max(32u, uint32_t(std::lround(desc.width * aux_scale)) & ~1u);
      tex_h = std::max(32u, uint32_t(std::lround(desc.height * aux_scale)) & ~1u);
    } else if (state_->use_aux_rt_scale && state_->aux_rt_scale < 0.99f && !depth && desc.samples == 1 && IsAuxBloomSize(guest.width, guest.height)) {
      aux_scale = state_->aux_rt_scale;
      tex_w = std::max(8u, uint32_t(std::lround(desc.width * aux_scale)));
      tex_h = std::max(8u, uint32_t(std::lround(desc.height * aux_scale)));
    }
    td.width = tex_w;
    td.height = tex_h;
    td.sampleCount = desc.samples;
    td.mipmapLevelCount = 1;
    td.usage = (!depth && desc.samples == 1 && !state_->use_lossless_tex)
        ? (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)
        : (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);

    id<MTLTexture> tex = state_->AllocPrivateTexture(td, !depth && desc.samples == 1);
    if (!tex) return MetalError(evidence, "native-metal-surface-create");

    State::Surface surface;
    surface.desc = desc;
    surface.guest = guest;
    surface.texture = tex;
    surface.gpu_id = tex.gpuResourceID;
    surface.tex_w = tex_w;
    surface.tex_h = tex_h;
    surface.aux_scale = aux_scale;
    state_->surfaces.emplace(desc.key, std::move(surface));
    evidence = fmt::format("{{\"created\":true,\"key\":{},\"width\":{},\"height\":{},\"samples\":{}}}",
                           desc.key, desc.width, desc.height, desc.samples);
    return true;
  }
}

bool Backend::EnsureSurface(const SurfaceDesc& desc, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-surface-owner");
  if (auto it = state_->surfaces.find(desc.key); it != state_->surfaces.end()) {
    const auto& d = it->second.desc;
    SurfaceDesc host = state_->render_mode.Host(desc);
    if (state_->eff_msaa_cap > 0u && host.samples > state_->eff_msaa_cap) host.samples = state_->eff_msaa_cap;
    if (d.width == host.width && d.height == host.height && d.format == host.format && d.samples == host.samples) {
      evidence = fmt::format("{{\"ensured\":true,\"created\":false,\"key\":{}}}", desc.key);
      return true;
    }
    std::string destroyed;
    if (!DestroySurface(desc.key, destroyed)) {
      evidence = destroyed;
      return false;
    }
  }
  return CreateSurface(desc, evidence);
}

bool Backend::DestroySurface(uint32_t key, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-surface-owner");
  auto it = state_->surfaces.find(key);
  if (it == state_->surfaces.end()) return MetalError(evidence, "native-surface-unknown");
  if (!state_->MaterializeBorrowedStage(key, true, false, evidence)) return false;
  if (it->second.alias_count > 0 && !state_->MaterializeAliasedResolves(key, false, evidence)) return false;
  if (state_->batch.draw_color_surf == &it->second || state_->batch.draw_depth_surf == &it->second) {
    const bool dc = (state_->batch.draw_color_surf == &it->second);
    const bool dd = (state_->batch.draw_depth_surf == &it->second);
    state_->EndDrawPass(dc, dd, dd);
  }
  const uint64_t completed = state_->completion->Completed();
  const bool in_flight = state_->InFlight(it->second.last_use) || (state_->batch_open && it->second.last_use == state_->batch.sequence);
  if (in_flight) {
    state_->retired_surfaces.push_back(std::move(it->second));
  } else {
    state_->UntrackResidency(it->second.texture);
  }
  state_->surfaces.erase(it);
  state_->Reclaim(completed);
  evidence = fmt::format("{{\"destroyed\":true,\"key\":{},\"deferred\":{}}}", key, in_flight);
  return true;
}

bool Backend::ClearSurfaces(const ClearRequest& request, uint64_t& fence, std::string& evidence) {
  profile::Timer profile(profile::kEngineClear);
  fence = 0;
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id() ||
      state_->operation_poisoned || state_->unproved_execution)
    return MetalError(evidence, "native-clear-owner-or-state");

  std::vector<State::Surface*> colors;
  for (uint32_t key : request.color_keys) {
    if (!key || !request.clear_color) continue;
    auto it = state_->surfaces.find(key);
    if (it == state_->surfaces.end() || it->second.desc.format != SurfaceFormat::Color8888)
      return MetalError(evidence, "native-clear-color-surface-unknown");
    colors.push_back(&it->second);
  }
  State::Surface* depth = nullptr;
  if (request.depth_key && (request.clear_depth || request.clear_stencil)) {
    auto it = state_->surfaces.find(request.depth_key);
    if (it == state_->surfaces.end() || it->second.desc.format != SurfaceFormat::DepthStencil)
      return MetalError(evidence, "native-clear-depth-surface-unknown");
    depth = &it->second;
  }
  for (float ch : request.color) if (!std::isfinite(ch)) return MetalError(evidence, "native-clear-color-value");
  if (!std::isfinite(request.depth)) return MetalError(evidence, "native-clear-depth-value");

  const char* reason = nullptr;
  if (!state_->OpenBatch(reason)) return MetalError(evidence, reason);
  ++state_->prof_clears;

  const bool skip_shadow = state_->ShouldSkipShadowThisFrame();
  // v23.17 Round-Robin NPC shadows (128x128): Hero 256x256 stays 60 Hz; NPCs alternate 50%/frame.
  for (auto* surface : colors) {
    if (IsNpcShadowSize(surface->desc.width, surface->desc.height)) {
      HostRect rchk;
      if (ClearRect(state_->render_mode.scale, request, surface->desc.width, surface->desc.height, rchk) &&
          rchk.left == 0 && rchk.top == 0 &&
          rchk.right == int32_t(surface->desc.width) && rchk.bottom == int32_t(surface->desc.height)) {
        state_->last_npc_shadow_clear = request.color;
        state_->shadow_seen_this_frame = true;
        const uint32_t npc_slot = state_->frame_npc_shadow_idx++;
        if (state_->use_shadow_rr && state_->use_shadow_halfrate <= 0) {
          state_->skip_cur_npc_shadow = (state_->shadow_warm_frames >= 4u) &&
                                        (((npc_slot + uint32_t(state_->presents)) & 1u) == 1u);
        } else {
          state_->skip_cur_npc_shadow = false;
        }
      }
    } else {
      state_->skip_cur_npc_shadow = false;
    }
  }
  auto should_skip_surf = [&](const State::Surface* srf) -> bool {
    if (!srf) return false;
    if (skip_shadow && IsSquareShadowSize(srf->desc.width, srf->desc.height)) return true;
    if (state_->skip_cur_npc_shadow && IsNpcShadowSize(srf->desc.width, srf->desc.height)) return true;
    return false;
  };
  @autoreleasepool {
    // CoW safety FIRST: materialize any borrowed stage; on full 1x color clear prefer Zero-Blit RT Pool Swap!
    for (auto* surface : colors) {
      if (should_skip_surf(surface)) continue;
      HostRect rect;
      if (!ClearRect(state_->render_mode.scale, request, surface->desc.width, surface->desc.height, rect)) continue;
      if (!state_->MaterializeBorrowedStage(surface->desc.key, true, false, evidence)) return false;
      const bool is_full = (rect.left == 0 && rect.top == 0 &&
                            rect.right == int32_t(surface->desc.width) &&
                            rect.bottom == int32_t(surface->desc.height));
      if (surface->alias_count > 0) {
        if (!(is_full && state_->use_swap_resolve && surface->desc.samples == 1 &&
              state_->TrySwapAliasedSurface(*surface))) {
          if (!state_->MaterializeAliasedResolves(surface->desc.key, false, evidence, true)) return false;
        }
      }
    }
    if (state_->IsDrawPassActive()) {
      bool disc_c = false, disc_d = false, disc_s = false;
      for (auto* surface : colors) {
        if (should_skip_surf(surface)) continue;
        HostRect rect;
        if (ClearRect(state_->render_mode.scale, request, surface->desc.width, surface->desc.height, rect) &&
            rect.left == 0 && rect.top == 0 && rect.right == int32_t(surface->desc.width) &&
            rect.bottom == int32_t(surface->desc.height) && state_->batch.draw_color_surf == surface) {
          disc_c = true;
        }
      }
      if (depth && !should_skip_surf(depth)) {
        HostRect rect;
        if (ClearRect(state_->render_mode.scale, request, depth->desc.width, depth->desc.height, rect) &&
            rect.left == 0 && rect.top == 0 && rect.right == int32_t(depth->desc.width) &&
            rect.bottom == int32_t(depth->desc.height) && state_->batch.draw_depth_surf == depth) {
          disc_d = request.clear_depth;
          disc_s = request.clear_stencil;
        }
      }
      if (disc_c || disc_d || disc_s) {
        state_->EndDrawPass(disc_c, disc_d, disc_s);
      }
    }
    for (auto* surface : colors) {
      if (should_skip_surf(surface)) continue;
      HostRect rect;
      if (!ClearRect(state_->render_mode.scale, request, surface->desc.width, surface->desc.height, rect)) continue;
      if (rect.left == 0 && rect.top == 0 && rect.right == int32_t(surface->desc.width) &&
          rect.bottom == int32_t(surface->desc.height)) {
        if (state_->IsDrawPassActive() && state_->batch.draw_color_surf == surface) state_->EndDrawPass(true, false, false);
        surface->pending_clear_color = true;
        surface->clear_color_val = request.color;
      } else {
        const uint32_t tw = surface->tex_w ? surface->tex_w : surface->desc.width;
        const uint32_t th = surface->tex_h ? surface->tex_h : surface->desc.height;
        const double ax_x = double(tw) / double(surface->desc.width);
        const double ax_y = double(th) / double(surface->desc.height);
        const NSUInteger cl = NSUInteger(std::clamp(int32_t(std::lround(rect.left * ax_x)), 0, int32_t(tw)));
        const NSUInteger ct = NSUInteger(std::clamp(int32_t(std::lround(rect.top * ax_y)), 0, int32_t(th)));
        const NSUInteger cr = NSUInteger(std::clamp(int32_t(std::lround(rect.right * ax_x)), int32_t(cl), int32_t(tw)));
        const NSUInteger cb = NSUInteger(std::clamp(int32_t(std::lround(rect.bottom * ax_y)), int32_t(ct), int32_t(th)));
        if (cr <= cl || cb <= ct) continue;
        if (surface->HasPendingClear()) state_->FlushPendingClear(*surface);
        state_->EndDrawPass();
        state_->EndBlitEncoder();
        if (!state_->EnsureBuiltInPipelines(evidence)) return false;
        MTLRenderPassDescriptor* rp = state_->FreshAuxRp();
        rp.colorAttachments[0].texture = surface->texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderPipelineState> clear_pso = state_->GetClearColorPso(surface->desc.samples);
        if (!clear_pso) return MetalError(evidence, "native-metal-clear-color-pso");
        id<MTLRenderCommandEncoder> enc = [state_->batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
        if (enc) state_->batch.cmd_buf_encoded = true;
        [enc setRenderPipelineState:clear_pso];
        [enc setViewport:{0.0, 0.0, double(tw), double(th), 0.0, 1.0}];
        [enc setScissorRect:{cl, ct, cr - cl, cb - ct}];
        [enc setFragmentBytes:request.color.data() length:16 atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        ++state_->prof_rp;
      }
      surface->last_use = state_->batch.sequence;
    }

    if (depth && !should_skip_surf(depth)) {
      HostRect rect;
      if (ClearRect(state_->render_mode.scale, request, depth->desc.width, depth->desc.height, rect)) {
        if (rect.left == 0 && rect.top == 0 && rect.right == int32_t(depth->desc.width) &&
            rect.bottom == int32_t(depth->desc.height)) {
          if (state_->IsDrawPassActive() && state_->batch.draw_depth_surf == depth)
            state_->EndDrawPass(false, request.clear_depth, request.clear_stencil);
          if (request.clear_depth) { depth->pending_clear_depth = true; depth->clear_depth_val = request.depth; }
          if (request.clear_stencil) {
            depth->pending_clear_stencil = true;
            depth->clear_stencil_val = request.stencil;
            depth->stencil_is_zero_lazy = (request.stencil == 0);
            depth->has_stencil_data = (request.stencil != 0);
          }
        } else {
          const uint32_t dtw = depth->tex_w ? depth->tex_w : depth->desc.width;
          const uint32_t dth = depth->tex_h ? depth->tex_h : depth->desc.height;
          const double dax_x = double(dtw) / double(depth->desc.width);
          const double dax_y = double(dth) / double(depth->desc.height);
          const NSUInteger dl = NSUInteger(std::clamp(int32_t(std::lround(rect.left * dax_x)), 0, int32_t(dtw)));
          const NSUInteger dt = NSUInteger(std::clamp(int32_t(std::lround(rect.top * dax_y)), 0, int32_t(dth)));
          const NSUInteger dr = NSUInteger(std::clamp(int32_t(std::lround(rect.right * dax_x)), int32_t(dl), int32_t(dtw)));
          const NSUInteger db = NSUInteger(std::clamp(int32_t(std::lround(rect.bottom * dax_y)), int32_t(dt), int32_t(dth)));
          if (dr > dl && db > dt) {
            if (depth->HasPendingClear()) state_->FlushPendingClear(*depth);
            state_->EndDrawPass();
            state_->EndBlitEncoder();
            if (!state_->EnsureBuiltInPipelines(evidence)) return false;
            MTLRenderPassDescriptor* rp = state_->FreshAuxRp();
            rp.depthAttachment.texture = depth->texture;
            rp.depthAttachment.loadAction = MTLLoadActionLoad;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            rp.stencilAttachment.texture = depth->texture;
            if (depth->stencil_is_zero_lazy) {
              rp.stencilAttachment.loadAction = MTLLoadActionClear;
              rp.stencilAttachment.clearStencil = 0;
              depth->stencil_is_zero_lazy = false;
            } else {
              rp.stencilAttachment.loadAction = MTLLoadActionLoad;
            }
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
            id<MTLRenderPipelineState> clear_pso = state_->GetClearDepthPso(depth->desc.samples);
            if (!clear_pso) return MetalError(evidence, "native-metal-clear-depth-pso");
            id<MTLRenderCommandEncoder> enc = [state_->batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
            if (enc) state_->batch.cmd_buf_encoded = true;
            [enc setRenderPipelineState:clear_pso];
            id<MTLDepthStencilState> dss = (request.clear_depth && request.clear_stencil) ? state_->dss_clear_ds
                                         : request.clear_depth ? state_->dss_clear_depth
                                                               : state_->dss_clear_stencil;
            [enc setDepthStencilState:dss];
            [enc setStencilReferenceValue:request.stencil];
            [enc setViewport:{0.0, 0.0, double(dtw), double(dth), 0.0, 1.0}];
            [enc setScissorRect:{dl, dt, dr - dl, db - dt}];
            const float z = request.depth;
            [enc setVertexBytes:&z length:sizeof(z) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            ++state_->prof_rp;
            if (request.clear_stencil) {
              depth->stencil_is_zero_lazy = false;
              depth->has_stencil_data = true;
            }
          }
        }
      }
      depth->last_use = state_->batch.sequence;
    }
  }

  fence = state_->batch.sequence;
  ++state_->batch.operations;
  ++state_->operations;
  evidence = fmt::format("{{\"cleared\":true,\"fence\":{},\"color_surfaces\":{},\"depth\":{}}}",
                         fence, colors.size(), depth != nullptr);
  return true;
}

bool Backend::WaitIdle(std::string& evidence) { return Wait(true, evidence); }
bool Backend::WaitSubmitted(std::string& evidence) { return Wait(false, evidence); }

bool Backend::Wait(bool close, std::string& evidence) {
  profile::Timer profile(profile::kEngineWaitIdle);
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-idle-owner");
  const char* reason = nullptr;
  if (close && !state_->CloseBatch(reason)) return MetalError(evidence, reason);
  const uint64_t target = state_->pending_sequence;
  const bool waited = !target || state_->completion->WaitFor(target, kWaitBudget);
  const uint64_t completed = state_->completion->Completed();
  const bool ok = waited && completed >= target;
  if (ok) {
    state_->pending_sequence = 0;
    state_->Reclaim(completed);
  }
  evidence = fmt::format("{{\"idle\":{},\"target\":{},\"observed_completed\":{}}}", ok, target, completed);
  return ok;
}

bool Backend::CloseFrame(FrameEvent event, uint64_t& target, std::string& evidence) {
  target = 0;
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id() || !event ||
      state_->operation_poisoned || state_->unproved_execution)
    return MetalError(evidence, "native-frame-owner-or-state");
  const char* reason = nullptr;
  if (!state_->CloseBatch(reason)) return MetalError(evidence, reason);
  state_->frame_kicks = 0;
  state_->pipeline_set.EndFrame();
  target = state_->next_sequence - 1;
  if (!state_->completion->SetEventOnCompletion(target, std::move(event)))
    return MetalError(evidence, "native-frame-event");
  evidence = fmt::format("{{\"closed\":true,\"target\":{},\"completed\":{}}}",
                         target, state_->completion->Completed());
  return true;
}

bool Backend::AttachWindow(const platform::NativeWindow& window, std::string& evidence, const PresentMode& mode) {
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() || s.Attached() ||
      window.kind != platform::NativeWindow::Kind::kMetal || !window.window)
    return MetalError(evidence, "native-metal-attach-owner-or-window");

  id raw_obj = (__bridge id)window.window;
  CAMetalLayer* layer = nil;
  const void* layer_ptr = window.window;
  if ([raw_obj isKindOfClass:[CAMetalLayer class]]) {
    layer = (CAMetalLayer*)raw_obj;
  } else {
    layer_ptr = naruto_ios_ensure_metal_layer(window.window);
    if (layer_ptr) layer = (__bridge CAMetalLayer*)layer_ptr;
  }
  if (!layer) return MetalError(evidence, "native-metal-layer-null");
  layer.device = s.device;
  layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  layer.framebufferOnly = YES;  // Enables Apple A19 hardware AFBC lossless compression!
  layer.maximumDrawableCount = 3;
  layer.presentsWithTransaction = NO;
  layer.allowsNextDrawableTimeout = YES;

  s.window = window;
  s.metal_layer = layer;
  s.present_mode = mode;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    InitIosTogglesLocked();
    g_ios_active_metal_layer = layer;
  }
  ApplyMetalHudLive(layer, naruto_ios_get_metal_hud_enabled() != 0);
  ApplyFpsMeterLive(naruto_ios_get_fps_meter_enabled() != 0);
  uint32_t w = 0, h = 0;
  if (platform::ClientSize(window, w, h)) {
    s.swap_w = w;
    s.swap_h = h;
  }
  if (!s.EnsureBuiltInPipelines(evidence)) return false;
  if (@available(iOS 17.0, *)) {
    if (s.use_displaylink) {
      s.display_link_host = [[NarutoMetalDisplayLinkHost alloc] initWithMetalLayer:layer];
    }
  }
  if (s.use_lock_60hz && !s.display_link_host) {
    s.fixed_60hz_pin = [[NarutoFixed60HzPin alloc] init];
  }

  std::fprintf(stderr, "[ios_metal] Attached CAMetalLayer %p (drawable=%.0fx%.0f, client=%ux%u)\n",
               layer_ptr, layer.drawableSize.width, layer.drawableSize.height, s.swap_w, s.swap_h);
  evidence = fmt::format("{{\"attached\":true,\"backend\":\"Native/Metal3\",\"size\":[{},{}]}}", s.swap_w, s.swap_h);
  return true;
}

bool Backend::DetachWindow(std::string& evidence) {
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-detach-owner");
  if (!WaitIdle(evidence)) return false;
  {
    std::lock_guard lk(g_ios_toggle_mtx);
    if (g_ios_active_metal_layer == s.metal_layer) g_ios_active_metal_layer = nil;
  }
  if (s.fixed_60hz_pin) {
    [s.fixed_60hz_pin invalidate];
    s.fixed_60hz_pin = nil;
  }
  if (@available(iOS 17.0, *)) {
    if (s.display_link_host) {
      [(NarutoMetalDisplayLinkHost*)s.display_link_host invalidate];
      s.display_link_host = nil;
    }
  }
  s.metal_layer = nil;
  s.window = {};
  s.stages = {};
  s.has_borrowed_stage = false;
  s.fx_scaler = nil;
  s.fx_input = nil;
  s.fx_output = nil;
  evidence = "{\"detached\":true,\"presentation_retired\":true}";
  return true;
}

bool Backend::SetGammaRamp(const std::array<uint16_t, 768>& words, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-gamma-owner");
  for (size_t i = 0; i < words.size(); ++i) state_->gamma[i] = words[i] >> 6;
  state_->gamma_ramp_dirty = true;
  evidence = "{\"gamma\":true}";
  return true;
}

bool Backend::SetVsync(bool enabled, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-vsync-owner");
  state_->present_mode.vsync = enabled;
  evidence = fmt::format("{{\"vsync\":{}}}", enabled);
  return true;
}

bool Backend::Reconfigure(const RenderMode& requested, const PresentMode& present, std::string& evidence) {
  RenderMode render = requested;
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-reconfigure-owner-or-state");
  if (!ValidLiveModes(s.render_mode, render, present)) return MetalError(evidence, "native-reconfigure-mode");

  const char* env_msaa_raw = std::getenv("NARUTO_IOS_MSAA");
  const bool has_env_msaa = (env_msaa_raw && env_msaa_raw[0]);
  const int ios_msaa = naruto_ios_get_msaa_mode();
  const uint32_t eff_msaa_req = ((has_env_msaa || requested.msaa_samples == 0) && ios_msaa > 0)
      ? uint32_t(ios_msaa) : requested.msaa_samples;
  if (eff_msaa_req == 1u) {
    render.msaa_samples = 1u;
  } else {
    render.msaa_samples = SupportedSamples(eff_msaa_req, [&](uint32_t samples) {
      return [s.device supportsTextureSampleCount:samples] == YES;
    });
  }
  const bool targets = (render.scale.x != s.render_mode.scale.x ||
                        render.scale.y != s.render_mode.scale.y ||
                        render.msaa_samples != s.render_mode.msaa_samples);
  for (const auto& [key, surface] : s.surfaces) {
    const auto desc = render.Host(surface.guest);
    if (!desc.width || !desc.height || desc.width > 8192 || desc.height > 8192)
      return MetalError(evidence, "native-reconfigure-surface-size");
  }
  if (!s.MaterializeBorrowedStage(0, false, true, evidence)) return false;
  if (!s.MaterializeAliasedResolves(0, true, evidence)) return false;
  if (!WaitIdle(evidence)) return false;
  s.ClearRtPool();

  const auto old_render = s.render_mode;
  decltype(s.surfaces) old_surfaces;
  if (targets) {
    old_surfaces.swap(s.surfaces);
    s.render_mode = render;
    s.eff_msaa_cap = render.msaa_samples;
    for (const auto& [key, surface] : old_surfaces) {
      if (!CreateSurface(surface.guest, evidence)) {
        for (const auto& [_, made] : s.surfaces) s.UntrackResidency(made.texture);
        s.surfaces.clear();
        s.surfaces.swap(old_surfaces);
        s.render_mode = old_render;
        s.eff_msaa_cap = old_render.msaa_samples;
        return false;
      }
    }
    for (const auto& [_, old_surf] : old_surfaces) s.UntrackResidency(old_surf.texture);
  }
  s.present_mode = present;
  s.render_mode = render;
  s.eff_msaa_cap = render.msaa_samples;
  s.pipeline_msaa.store(render.msaa_samples, std::memory_order_relaxed);
  evidence = fmt::format("{{\"applied\":true,\"backend\":\"Native/Metal3\",\"targets_rebuilt\":{},\"msaa_samples\":{}}}",
                         targets, render.msaa_samples);
  return true;
}

bool Backend::StageFront(uint32_t key, uint32_t& slot, std::string& evidence) {
  slot = UINT32_MAX;
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() || !s.Attached())
    return MetalError(evidence, "native-stage-owner-or-window");

  id<MTLTexture> src_tex = nil;
  uint64_t* last = nullptr;
  uint32_t width = 0, height = 0;
  State::Surface* surf_to_flush = nullptr;

  uint32_t stage_src_key = key;
  bool stage_src_is_surf = false;
  if (auto it = s.textures.find(key); it != s.textures.end() && it->second.texture) {
    auto& t = it->second;
    if (t.depth || !t.content_defined) return MetalError(evidence, "native-present-content-undefined");
    src_tex = t.texture;
    last = &t.last_use;
    width = uint32_t(src_tex.width);
    height = uint32_t(src_tex.height);
    if (t.alias_surface_key != 0) {
      stage_src_key = t.alias_surface_key;
      stage_src_is_surf = true;
    }
  } else if (auto it = s.surfaces.find(key); it != s.surfaces.end() &&
             it->second.desc.samples == 1 && it->second.desc.format == SurfaceFormat::Color8888) {
    auto& t = it->second;
    surf_to_flush = &t;
    src_tex = t.texture;
    last = &t.last_use;
    width = uint32_t(src_tex.width);
    height = uint32_t(src_tex.height);
  } else {
    return MetalError(evidence, "native-stage-source-unknown");
  }

  auto& stage = s.stages[s.staged_frames % s.stages.size()];
  if (stage.staged && !stage.presented) return MetalError(evidence, "native-stage-slot-not-presented");

  const char* reason = nullptr;
  if (!s.OpenBatch(reason)) return MetalError(evidence, reason);
  if (surf_to_flush && surf_to_flush->HasPendingClear()) s.FlushPendingClear(*surf_to_flush);

  const auto copies = PresentCopies(s.render_mode.scale, width, height);
  const bool zero_copy_ok = (copies.size() == 1 &&
                             copies[0].dest_x == 0 && copies[0].dest_y == 0 &&
                             copies[0].source.left == 0 && copies[0].source.top == 0 &&
                             copies[0].source.right == int32_t(width) &&
                             copies[0].source.bottom == int32_t(height));

  if (zero_copy_ok) {
    if (surf_to_flush && s.IsDrawPassActive() && s.batch.draw_color_surf == surf_to_flush) {
      s.EndDrawPass();
    }
    // Zero-Copy StageFront: skip full-frame blit; Present() samples src_tex directly in the same CB!
    stage.borrowed_tex = src_tex;
    stage.width = width;
    stage.height = height;
    stage.source_key = stage_src_is_surf ? stage_src_key : key;
    stage.source_is_surface = stage_src_is_surf || (surf_to_flush != nullptr);
    stage.is_borrowed = true;
    s.has_borrowed_stage = true;
    ++s.prof_zc_stage;
  } else {
    @autoreleasepool {
      if (!stage.texture || stage.width != width || stage.height != height) {
        if (stage.texture) s.batch.retained_objs.push_back(stage.texture);
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:width height:height mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead;
        stage.texture = [s.device newTextureWithDescriptor:d];
        if (!stage.texture) return MetalError(evidence, "native-stage-image");
        stage.width = width;
        stage.height = height;
      }
      stage.borrowed_tex = nil;
      stage.is_borrowed = false;
      stage.source_key = 0;
      s.RefreshHasBorrowedStage();
      stage.source_is_surface = false;

      id<MTLBlitCommandEncoder> blit = s.BlitEncoder();
      for (const GapCopy& g : copies) {
        [blit copyFromTexture:src_tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(g.source.left, g.source.top, 0)
                   sourceSize:MTLSizeMake(g.source.right - g.source.left, g.source.bottom - g.source.top, 1)
                    toTexture:stage.texture
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(g.dest_x, g.dest_y, 0)];
      }
    }
  }

  *last = stage.last_use = s.batch.sequence;
  stage.staged = true;
  stage.presented = false;
  slot = uint32_t(s.staged_frames++ % s.stages.size());
  ++s.batch.operations;
  evidence = fmt::format("{{\"staged\":true,\"slot\":{},\"key\":{},\"size\":[{},{}]}}", slot, key, width, height);
  return true;
}

bool Backend::Present(uint32_t slot, bool capture, std::vector<uint8_t>& bgra, uint32_t& width,
                      uint32_t& height, std::string& evidence, bool& presented) {
  presented = false;
  auto& s = *state_;
  bgra.clear();
  width = height = 0;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() || !s.Attached() || slot >= s.stages.size())
    return MetalError(evidence, "native-present-owner-or-slot");
  auto& stage = s.stages[slot];
  if (!stage.staged || stage.presented) return MetalError(evidence, "native-present-slot-not-staged");

  auto skipped = [&](const char* why) {
    stage.presented = true;
    stage.borrowed_tex = nil;
    stage.is_borrowed = false;
    s.RefreshHasBorrowedStage();
    evidence = fmt::format("{{\"presented\":false,\"skipped\":\"{}\"}}", why);
    return true;
  };

  uint32_t width_now = 0, height_now = 0;
  if (!platform::ClientSize(s.window, width_now, height_now)) {
    const char* rsn = nullptr;
    (void)s.CloseBatch(rsn);
    return skipped("window-empty");
  }

  bool used_metalfx_out = false;
  uint32_t dw = 0, dh = 0;
  uint64_t seq = 0;
  bool ui = false;
  id<MTLBuffer> readback_buf = nil;
  size_t readback_bytes = 0;
  const char* reason = nullptr;
  {
    // Acquire GPU lifecycle lock ONLY around drawable acquire + encode + commit (released before disk I/O / wait!)
    IosGpuScopeGuard gpu_scope;

    // v16 Late nextDrawable: commit finished 3D scene CB BEFORE blocking in [metal_layer nextDrawable]
    // so the Apple A19 GPU immediately starts executing the 3D frame with zero idle bubble!
    if (s.use_late_drawable && s.batch_open) {
      if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
    }

    @autoreleasepool {
      if (!s.EnsureBuiltInPipelines(evidence)) return false;

      const CGSize cur_sz = s.metal_layer.drawableSize;
      dw = uint32_t(std::lround(cur_sz.width));
      dh = uint32_t(std::lround(cur_sz.height));
      if (dw == 0 || dh == 0) {
        dw = width_now;
        dh = height_now;
        s.metal_layer.drawableSize = CGSizeMake(dw, dh);
      }
      s.swap_w = dw;
      s.swap_h = dh;

      if (naruto_ios_gpu_is_paused()) {
        return skipped("gpu-paused");
      }
      id<CAMetalDrawable> drawable = nil;
      const bool using_dl = (s.use_displaylink && s.display_link_host != nil);
      if (@available(iOS 17.0, *)) {
        if (using_dl) {
          drawable = [(NarutoMetalDisplayLinkHost*)s.display_link_host acquireDrawableWithTimeoutMs:55];
        }
      }
      // iOS 27+ throws CAMetalLayerInvalidOperation if -nextDrawable is called while CAMetalDisplayLink is attached.
      if (!using_dl && !drawable && !naruto_ios_gpu_is_paused()) {
        drawable = [s.metal_layer nextDrawable];
      }
      if (naruto_ios_gpu_is_paused()) {
        return skipped("gpu-paused");
      }
      if (!drawable || !drawable.texture) {
        if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
        return skipped("no-drawable");
      }
    if (!s.OpenBatch(reason)) return MetalError(evidence, reason);
    s.EndDrawPass();
    s.EndBlitEncoder();
    id<MTLTexture> back_tex = drawable.texture;
    dw = uint32_t(back_tex.width);
    dh = uint32_t(back_tex.height);

    // Keep drawable alive in batch.retained_objs for commandBufferWithUnretainedReferences safety
    s.batch.retained_objs.push_back(drawable);

    id<MTLTexture> render_tex = back_tex;
    if (capture) {
      MTLTextureDescriptor* cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:dw height:dh mipmapped:NO];
      cd.storageMode = MTLStorageModePrivate;
      cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> cap_tex = [s.device newTextureWithDescriptor:cd];
      if (!cap_tex) return MetalError(evidence, "native-present-capture-tex");
      s.batch.retained_objs.push_back(cap_tex);
      render_tex = cap_tex;
    }

    s.RefreshGammaRampBuffer();

    // Direct Scanout WIDE geometry directly inside Metal Present (0=16:9, 1=Stretch)
    const int wide_mode = naruto_ios_get_wide_mode();
    uint32_t ox = 0, oy = 0, vw = dw, vh = dh;
    const float src_org_x = 0.0f, src_org_y = 0.0f, src_ext_x = 1.0f, src_ext_y = 1.0f;
    uint32_t fx_out_w = dw, fx_out_h = dh;

    if (wide_mode == 0) {
      const double aspect = std::min(double(dw) / stage.width, double(dh) / stage.height);
      vw = std::max(1u, uint32_t(std::lround(stage.width * aspect)));
      vh = std::max(1u, uint32_t(std::lround(stage.height * aspect)));
      ox = (dw - vw) / 2u;
      oy = (dh - vh) / 2u;
      fx_out_w = vw;
      fx_out_h = vh;
    }

    // Reuse the SAME MTLCommandBuffer from the frame batch -> 1 commit/frame!
    id<MTLCommandBuffer> cb = s.batch.cmd_buf;
    s.batch.cmd_buf_encoded = true;
    seq = s.batch.sequence;

    const uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const bool want_metalfx = s.ShouldRunMetalFx(now_ns);
    const bool can_upscale = (stage.width <= fx_out_w && stage.height <= fx_out_h) &&
                             (stage.width < fx_out_w || stage.height < fx_out_h);
    const bool use_fx = want_metalfx && can_upscale &&
                        s.EnsureMetalFx(stage.width, stage.height, fx_out_w, fx_out_h);

    struct PresentParams {
      float origin[2];
      float extent[2];
      float src_origin[2];
      float src_extent[2];
      uint32_t bypass_gamma;
      uint32_t _pad;
    } pp{{float(ox), float(oy)}, {float(vw), float(vh)},
         {src_org_x, src_org_y}, {src_ext_x, src_ext_y},
         s.gamma_is_identity ? 1u : 0u, 0u};

    id<MTLTexture> present_src = stage.is_borrowed ? stage.borrowed_tex : stage.texture;
    if (!present_src) return MetalError(evidence, "native-present-source-null");
    s.batch.retained_objs.push_back(present_src);

    id<MTLRenderCommandEncoder> present_enc = nil;
    if (use_fx) {
      s.batch.retained_objs.push_back(s.fx_scaler);
      s.batch.retained_objs.push_back(s.fx_output);
      id<MTLTexture> fx_src = present_src;
      const bool direct_fx_input = s.gamma_is_identity &&
          (present_src.pixelFormat == MTLPixelFormatRGBA8Unorm) &&
          ((present_src.usage & s.fx_scaler.colorTextureUsage) == s.fx_scaler.colorTextureUsage);
      if (!direct_fx_input) {
        s.batch.retained_objs.push_back(s.fx_input);
        // Pass 1: Gamma ramp into fx_input
        MTLRenderPassDescriptor* rp1 = s.FreshAuxRp();
        rp1.colorAttachments[0].texture = s.fx_input;
        rp1.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp1.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e1 = [cb renderCommandEncoderWithDescriptor:rp1];
        [e1 setRenderPipelineState:s.pso_present_gamma];
        [e1 setViewport:{0.0, 0.0, double(stage.width), double(stage.height), 0.0, 1.0}];
        [e1 setFragmentTexture:present_src atIndex:0];
        [e1 setFragmentBuffer:s.gamma_ramp_buf offset:0 atIndex:0];
        [e1 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e1 endEncoding];
        ++s.prof_rp;
        fx_src = s.fx_input;
      }

      // Pass 2: MetalFX Spatial Scaler (stage -> fx_out)
      s.fx_scaler.colorTexture = fx_src;
      s.fx_scaler.outputTexture = s.fx_output;
      [s.fx_scaler encodeToCommandBuffer:cb];

      // Pass 3: Present onto drawable (keep encoder OPEN for merged DrawUi!)
      MTLRenderPassDescriptor* rp3 = s.FreshAuxRp();
      rp3.colorAttachments[0].texture = render_tex;
      rp3.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp3.colorAttachments[0].storeAction = MTLStoreActionStore;
      present_enc = [cb renderCommandEncoderWithDescriptor:rp3];
      [present_enc setRenderPipelineState:s.pso_present_blit];
      [present_enc setViewport:{0.0, 0.0, double(dw), double(dh), 0.0, 1.0}];
      [present_enc setFragmentTexture:s.fx_output atIndex:0];
      [present_enc setFragmentBytes:&pp length:sizeof(pp) atIndex:1];
      [present_enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      ++s.prof_rp;
    } else {
      // Single-pass hardware bilinear + optional gamma + Direct-Scanout WIDE (keep encoder OPEN for DrawUi!)
      MTLRenderPassDescriptor* rp = s.FreshAuxRp();
      rp.colorAttachments[0].texture = render_tex;
      rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      present_enc = [cb renderCommandEncoderWithDescriptor:rp];
      [present_enc setRenderPipelineState:s.pso_present];
      [present_enc setViewport:{0.0, 0.0, double(dw), double(dh), 0.0, 1.0}];
      [present_enc setFragmentTexture:present_src atIndex:0];
      [present_enc setFragmentBuffer:s.gamma_ramp_buf offset:0 atIndex:0];
      [present_enc setFragmentBytes:&pp length:sizeof(pp) atIndex:1];
      [present_enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      ++s.prof_rp;
    }

    // Merge RmlUi directly into the SAME Render Pass (eliminates tile store + MTLLoadActionLoad!)
    ui = s.UiFrameVisible();
    if (ui && !s.DrawUiIntoEncoder(present_enc, dw, dh, seq, evidence)) {
      [present_enc endEncoding];
      return false;
    }
    [present_enc endEncoding];
    used_metalfx_out = use_fx;

    readback_bytes = size_t(dw) * dh * 4;
    if (capture) {
      readback_buf = [s.device newBufferWithLength:readback_bytes options:MTLResourceStorageModeShared];
      if (!readback_buf) return MetalError(evidence, "native-present-readback");
      s.batch.retained_objs.push_back(readback_buf);
      id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
      [blit copyFromTexture:render_tex
                sourceSlice:0 sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(dw, dh, 1)
                   toBuffer:readback_buf
          destinationOffset:0
     destinationBytesPerRow:dw * 4u
   destinationBytesPerImage:readback_bytes];
      [blit endEncoding];
      MTLRenderPassDescriptor* rp_cap = s.FreshAuxRp();
      rp_cap.colorAttachments[0].texture = back_tex;
      rp_cap.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp_cap.colorAttachments[0].storeAction = MTLStoreActionStore;
      PresentParams cap_pp{{0.0f, 0.0f}, {float(dw), float(dh)}, {0.0f, 0.0f}, {1.0f, 1.0f}, 1u, 0u};
      id<MTLRenderCommandEncoder> enc_cap = [cb renderCommandEncoderWithDescriptor:rp_cap];
      [enc_cap setRenderPipelineState:s.pso_present_blit];
      [enc_cap setViewport:{0.0, 0.0, double(dw), double(dh), 0.0, 1.0}];
      [enc_cap setFragmentTexture:render_tex atIndex:0];
      [enc_cap setFragmentBytes:&cap_pp length:sizeof(cap_pp) atIndex:1];
      [enc_cap drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc_cap endEncoding];
    }

    // v23.19 FINAL: Combat-safe Live 60 / 30 FPS Metal hardware lock on fixed 60 Hz ProMotion pin:
    // - Konoha / menus in 30 FPS mode (eng_pace <= 35): 29.5 ms min duration -> 30.0 FPS, 0% interp CPU, -50% GPU
    // - 1v1 Combat (native 60 Hz fixed step -> eng_pace == 60) or 60 FPS mode: 14.5 ms -> smooth 60.0 FPS (no slow-mo!)
    const int fps_cap = naruto_ios_get_fps_cap_mode();
    const uint32_t eng_pace = naruto_ios_get_engine_pace_rate ? naruto_ios_get_engine_pace_rate() : uint32_t(fps_cap);
    if (fps_cap == 30 && eng_pace <= 35u) {
      [cb presentDrawable:drawable afterMinimumDuration:0.0295];
    } else if (s.use_lock_60hz) {
      [cb presentDrawable:drawable afterMinimumDuration:0.0145];
    } else {
      [cb presentDrawable:drawable];
    }
    if (s.shadow_seen_this_frame) {
      if (s.shadow_warm_frames < 10u) ++s.shadow_warm_frames;
      s.shadow_seen_this_frame = false;
    }
    s.frame_npc_shadow_idx = 0;
    s.skip_cur_npc_shadow = false;
    s.frame_kicks = 0;
    stage.last_use = seq;
    if (stage.is_borrowed) {
      if (stage.source_is_surface) {
        if (auto sit = s.surfaces.find(stage.source_key); sit != s.surfaces.end()) sit->second.last_use = seq;
      } else {
        if (auto tit = s.textures.find(stage.source_key); tit != s.textures.end()) tit->second.last_use = seq;
      }
    }
    if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
    stage.presented = true;
    stage.borrowed_tex = nil;
    stage.is_borrowed = false;
    s.RefreshHasBorrowedStage();
    if (++s.presents == 1) {
      std::fprintf(stderr, "[ios_metal] First frame presented (%ux%u, stage=%ux%u, ui=%d, fx=%d, wide=%d, gammaIdent=%d)\n",
                   dw, dh, stage.width, stage.height, ui ? 1 : 0, use_fx ? 1 : 0, wide_mode, s.gamma_is_identity ? 1 : 0);
    }
    }  // @autoreleasepool
  }  // end IosGpuScopeGuard before capture wait / archive disk I/O

  if (capture) {
    if (!s.completion->WaitFor(seq, kWaitBudget)) return MetalError(evidence, "native-present-capture-wait");
    width = dw;
    height = dh;
    const auto* ptr = static_cast<const uint8_t*>([readback_buf contents]);
    bgra.assign(ptr, ptr + readback_bytes);
  }

  naruto_ios_note_frame_present();
  s.UpdateThermalAndProf(used_metalfx_out);


  presented = true;
  evidence = fmt::format("{{\"presented\":true,\"backend\":\"Native/Metal3\",\"size\":[{},{}],\"fence\":{},\"ui\":{}}}",
                         dw, dh, seq, ui);
  return true;
}

bool Backend::UploadUiTexture(uint32_t key, uint32_t width, uint32_t height,
                              const std::vector<uint8_t>& rgba, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id() ||
      state_->operation_poisoned || state_->unproved_execution)
    return MetalError(evidence, "native-ui-owner-or-state");
  if (!state_->WriteUiTexture(key, width, height, rgba.data(), evidence)) return false;
  evidence = fmt::format("{{\"uploaded\":true,\"key\":{},\"size\":[{},{}]}}", key, width, height);
  return true;
}

bool Backend::ReleaseUiTexture(uint32_t key, std::string& evidence) {
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-ui-release-owner");
  auto it = key ? s.ui_textures.find(key) : s.ui_textures.end();
  if (it != s.ui_textures.end()) {
    if (s.InFlight(it->second.last_use)) s.retired_ui_textures.push_back(std::move(it->second));
    s.ui_textures.erase(it);
  }
  evidence = fmt::format("{{\"released\":true,\"key\":{}}}", key);
  return true;
}

bool Backend::SetUiFrame(UiFrame frame, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-ui-frame-owner");
  state_->ui_frame = std::move(frame);
  evidence = fmt::format("{{\"set\":true,\"draws\":{}}}", state_->ui_frame.draws.size());
  return true;
}

std::string Backend::ResourceCounts() {
  return fmt::format("{{\"backend\":\"Native/Metal3\",\"surfaces\":{},\"textures\":{},\"sampled\":{},\"buffers\":{},"
                     "\"batches_in_flight\":{},\"depth_resolves\":{}}}",
                     state_->surfaces.size(), state_->textures.size(), state_->sampled.size(),
                     state_->buffers.size(), state_->batches_in_flight.size(), state_->depth_resolves);
}

bool Backend::LiveResources(ResourceKeys& keys, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-release-remaining-owner");
  for (const auto& [k, _] : state_->surfaces) keys.surfaces.push_back(k);
  for (const auto& [k, _] : state_->textures) keys.textures.push_back(k);
  for (const auto& [k, _] : state_->sampled) keys.sampled.push_back(k);
  for (const auto& [k, _] : state_->buffers) keys.buffers.push_back(k);
  std::sort(keys.surfaces.begin(), keys.surfaces.end());
  std::sort(keys.textures.begin(), keys.textures.end());
  std::sort(keys.sampled.begin(), keys.sampled.end());
  std::sort(keys.buffers.begin(), keys.buffers.end());
  return true;
}

bool Backend::ReleaseTexture(uint32_t key, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-texture-release-owner");
  if (auto it = state_->textures.find(key); it != state_->textures.end()) {
    if (!state_->MaterializeBorrowedStage(key, false, false, evidence)) return false;
    state_->DetachTextureAlias(it->second);
    if (state_->InFlight(it->second.last_use) || (state_->batch_open && it->second.last_use == state_->batch.sequence)) {
      state_->retired_textures.push_back(std::move(it->second));
      ++state_->textures_retired;
    } else {
      state_->UntrackOwnedTextureIfUnused(it->second.owned_texture, &it->second);
      state_->UntrackSwizzleViews(it->second.views);
      ++state_->textures_released;
    }
    state_->textures.erase(it);
  }
  evidence = fmt::format("{{\"released\":true,\"key\":{}}}", key);
  return true;
}

bool Backend::ReleaseSampled(uint32_t address, std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-sampled-release-owner");
  if (auto it = state_->sampled.find(address); it != state_->sampled.end()) {
    uint64_t max_use = it->second.last_use;
    for (const auto& sl : it->second.ring) max_use = std::max(max_use, sl.last_use);
    it->second.last_use = max_use;
    if (state_->InFlight(max_use) || (state_->batch_open && max_use == state_->batch.sequence)) {
      state_->retired_sampled.push_back(std::move(it->second));
      ++state_->sampled_retired;
    } else {
      state_->UntrackResidency(it->second.texture);
      state_->UntrackSwizzleViews(it->second.views);
      for (const auto& sl : it->second.ring) {
        state_->UntrackResidency(sl.texture);
        state_->UntrackSwizzleViews(sl.views);
      }
      ++state_->sampled_released;
    }
    state_->sampled.erase(it);
  }
  evidence = fmt::format("{{\"released\":true,\"address\":{}}}", address);
  return true;
}

bool Backend::ResolveSurface(const ResolveRequest& request, uint64_t& fence, std::string& evidence) {
  profile::Timer profile(profile::kEngineResolve);
  fence = 0;
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-resolve-owner-or-state");

  auto source_it = s.surfaces.find(request.source_key);
  if (source_it == s.surfaces.end()) return MetalError(evidence, "native-resolve-source-unknown");
  auto& source = source_it->second;
  const bool depth = (source.desc.format == SurfaceFormat::DepthStencil);
  if (!request.dest_key || !request.dest_width || !request.dest_height)
    return MetalError(evidence, "native-resolve-destination");

  const HostResolve host = ResolveInHost(s.render_mode.scale, request);
  const bool sampled = !depth && source.desc.samples > 1 && request.sample >= 0;

  if (!s.MaterializeBorrowedStage(request.dest_key, false, false, evidence)) return false;

  @autoreleasepool {
    // v23.17 Round-Robin NPC Shadows (128x128 50%/frame, Hero 256x256 stays 60 Hz) + legacy halfrate
    if (!depth && IsSquareShadowSize(host.dest_width, host.dest_height)) {
      const bool skip_rr = s.skip_cur_npc_shadow && IsNpcShadowSize(host.dest_width, host.dest_height);
      if (skip_rr || s.ShouldSkipShadowThisFrame()) {
        auto dit = s.textures.find(request.dest_key);
        if (dit != s.textures.end() && dit->second.texture && dit->second.content_defined &&
            dit->second.width == host.dest_width && dit->second.height == host.dest_height) {
          ++s.prof_sh_half;
          fence = s.batch_open ? s.batch.sequence : (s.next_sequence - 1);
          evidence = fmt::format("{{\"resolved\":true,\"halfrate\":true,\"fence\":{},\"source\":{},\"dest\":{}}}",
                                 fence, request.source_key, request.dest_key);
          return true;
        }
        if (skip_rr) {
          // Brand-new NPC shadow dest_key spawning on a skipped slot: initialize cleanly with clear color for 1 frame
          const char* rsn = nullptr;
          if (!s.OpenBatch(rsn)) return MetalError(evidence, rsn);
          auto& dest_new = s.textures[request.dest_key];
          const float ax = source.aux_scale;
          const uint32_t dtw = (ax < 0.999f) ? (source.tex_w ? source.tex_w : std::max(8u, uint32_t(std::lround(host.dest_width * ax)))) : host.dest_width;
          const uint32_t dth = (ax < 0.999f) ? (source.tex_h ? source.tex_h : std::max(8u, uint32_t(std::lround(host.dest_height * ax)))) : host.dest_height;
          MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                       width:dtw height:dth mipmapped:NO];
          d.usage = s.use_lossless_tex
              ? (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)
              : (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView);
          dest_new.owned_texture = s.AllocPrivateTexture(d, true);
          if (!dest_new.owned_texture) return MetalError(evidence, "native-resolve-rr-spawn");
          dest_new.owned_gpu_id = dest_new.owned_texture.gpuResourceID;
          dest_new.owned_has_pfv = !s.use_lossless_tex;
          dest_new.texture = dest_new.owned_texture;
          dest_new.gpu_id = dest_new.owned_gpu_id;
          dest_new.has_pfv = dest_new.owned_has_pfv;
          dest_new.width = host.dest_width;
          dest_new.height = host.dest_height;
          dest_new.tex_w = dtw;
          dest_new.tex_h = dth;
          dest_new.depth = false;
          dest_new.render_target = true;
          dest_new.content_defined = true;
          s.EndDrawPass();
          s.EndBlitEncoder();
          MTLRenderPassDescriptor* rp = s.FreshAuxRp();
          rp.colorAttachments[0].texture = dest_new.texture;
          rp.colorAttachments[0].loadAction = MTLLoadActionClear;
          rp.colorAttachments[0].storeAction = MTLStoreActionStore;
          rp.colorAttachments[0].clearColor = MTLClearColorMake(
              s.last_npc_shadow_clear[0], s.last_npc_shadow_clear[1],
              s.last_npc_shadow_clear[2], s.last_npc_shadow_clear[3]);
          id<MTLRenderCommandEncoder> enc = [s.batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
          if (enc) { s.batch.cmd_buf_encoded = true; [enc endEncoding]; }
          dest_new.last_use = s.batch.sequence;
          ++s.prof_sh_half;
          fence = s.batch.sequence;
          evidence = fmt::format("{{\"resolved\":true,\"rr_spawn\":true,\"fence\":{},\"source\":{},\"dest\":{}}}",
                                 fence, request.source_key, request.dest_key);
          return true;
        }
        s.shadow_warm_frames = 0;
      } else {
        s.shadow_seen_this_frame = true;
      }
    }

    const bool same_size_req = (source.desc.width == host.dest_width && source.desc.height == host.dest_height);
    if (const char* uncovered = ResolveUncovered(request, depth, source.desc.samples, same_size_req))
      return MetalError(evidence, uncovered);

    HostBox box;
    if (!depth && source.desc.samples == 1 &&
        !CopyBox(host, request.has_rect, source.desc.width, source.desc.height, host.dest_width, host.dest_height, box))
      return MetalError(evidence, "native-resolve-empty-region");

    const char* reason = nullptr;
    if (!s.OpenBatch(reason)) return MetalError(evidence, reason);
    auto& dest = s.textures[request.dest_key];
    if (source.HasPendingClear()) s.FlushPendingClear(source);
    ++s.prof_resolves;

    if (s.logged_resolve_shapes.size() < 24u) {
      const uint64_t shape_sig = uint64_t(host.dest_width) | (uint64_t(host.dest_height) << 16) |
          (uint64_t(source.desc.samples) << 32) | (uint64_t(depth ? 1u : 0u) << 40);
      if (s.logged_resolve_shapes.insert(shape_sig).second) {
        std::fprintf(stderr, "[ios_metal][RES_SHAPE] key=0x%x %ux%u depth=%d samples=%u afbc=%d\n",
                     request.dest_key, host.dest_width, host.dest_height, depth ? 1 : 0,
                     source.desc.samples, s.use_lossless_tex ? 1 : 0);
      }
    }

    // v23.14 Zero-Blit Lazy CoW Resolve (including 256x256/128x128 shadow RTs when use_swap_resolve=1!)
    bool did_lazy_alias = false;
    if (s.use_lazy_resolve && source.cow_misses < 4u && !depth && source.desc.samples == 1 && !request.has_rect &&
        (s.use_swap_resolve || !IsSquareShadowSize(host.dest_width, host.dest_height)) &&
        host.dest_x == 0 && host.dest_y == 0 && same_size_req) {
      const auto copies = ResolveCopies(s.render_mode.scale, box, 0, 0);
      if (copies.size() == 1 && copies[0].dest_x == 0 && copies[0].dest_y == 0 &&
          copies[0].source.left == 0 && copies[0].source.top == 0 &&
          copies[0].source.right == int32_t(source.desc.width) &&
          copies[0].source.bottom == int32_t(source.desc.height)) {
        if (s.IsDrawPassActive() && s.batch.draw_color_surf == &source) s.EndDrawPass();
        s.DetachTextureAlias(dest);
        s.RetireTextureViews(dest);
        if (s.use_swap_resolve && dest.owned_texture) {
          s.ReturnOrRetireOwnedTexture(dest.owned_texture, dest.owned_gpu_id,
                                       dest.owned_has_pfv, dest.depth, dest.last_use, dest.shared_owned);
          dest.owned_texture = nil;
          dest.owned_gpu_id = {};
          dest.owned_has_pfv = !s.use_lossless_tex;
          dest.shared_owned = false;
        }
        dest.texture = source.texture;
        dest.gpu_id = source.gpu_id;
        dest.has_pfv = true;
        dest.width = host.dest_width;
        dest.height = host.dest_height;
        dest.tex_w = source.tex_w ? source.tex_w : host.dest_width;
        dest.tex_h = source.tex_h ? source.tex_h : host.dest_height;
        dest.depth = false;
        dest.render_target = true;
        dest.alias_surface_key = request.source_key;
        ++source.alias_count;
        ++s.prof_lazy_res;
        did_lazy_alias = true;
      }
    }
    if (__builtin_expect(s.rp_audit_active, 0) && s.rp_audit_log.size() < 160u) {
      s.rp_audit_log.push_back(fmt::format("RES({}x{},d={},s={},lazy={})",
          host.dest_width, host.dest_height, depth ? 1 : 0, source.desc.samples, did_lazy_alias ? 1 : 0));
    }

    if (!did_lazy_alias) {
      s.DetachTextureAlias(dest);
      const float ax = source.aux_scale;
      const uint32_t dtw = (ax < 0.999f) ? (same_size_req && source.tex_w ? source.tex_w : std::max(8u, uint32_t(std::lround(host.dest_width * ax)))) : host.dest_width;
      const uint32_t dth = (ax < 0.999f) ? (same_size_req && source.tex_h ? source.tex_h : std::max(8u, uint32_t(std::lround(host.dest_height * ax)))) : host.dest_height;
      if (!dest.owned_texture || dest.shared_owned || dest.width != host.dest_width || dest.height != host.dest_height ||
          dest.tex_w != dtw || dest.tex_h != dth || dest.depth != depth || (sampled && !dest.render_target)) {
        if (dest.owned_texture) {
          if (s.InFlight(dest.last_use) || (s.batch_open && dest.last_use == s.batch.sequence)) {
            s.retired_textures.push_back(std::move(dest));
            ++s.textures_retired;
          } else {
            s.UntrackOwnedTextureIfUnused(dest.owned_texture, &dest);
            s.UntrackSwizzleViews(dest.views);
          }
        }
        dest = State::Texture{};
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
            (depth ? MTLPixelFormatR32Float : MTLPixelFormatRGBA8Unorm)
            width:dtw height:dth mipmapped:NO];
        const bool need_view = !s.use_lossless_tex && (!s.use_lazy_afbc || (s.swizzled_tex_keys.count(request.dest_key) != 0));
        d.usage = need_view
            ? (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView)
            : (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        dest.owned_texture = s.AllocPrivateTexture(d, !depth);
        if (!dest.owned_texture) return MetalError(evidence, "native-resolve-destination-create");
        dest.owned_gpu_id = dest.owned_texture.gpuResourceID;
        dest.owned_has_pfv = need_view;
        dest.texture = dest.owned_texture;
        dest.gpu_id = dest.owned_gpu_id;
        dest.has_pfv = dest.owned_has_pfv;
        dest.width = host.dest_width;
        dest.height = host.dest_height;
        dest.tex_w = dtw;
        dest.tex_h = dth;
        dest.depth = depth;
        dest.render_target = true;
      } else {
        dest.texture = dest.owned_texture;
        dest.gpu_id = dest.owned_gpu_id;
        dest.has_pfv = dest.owned_has_pfv;
      }

      if (depth || sampled) {
        if (!s.ResolvePass(source, dest, request.sample, evidence)) return false;
        if (depth) ++s.depth_resolves;
      } else if (source.desc.samples > 1) {
        // v19 Inline TBDR Hardware MSAA Resolve inside the open E1 geometry pass!
        const bool can_inline_msaa =
            s.use_inline_msaa_resolve && s.batch.rec_active && s.batch.draw_color_surf == &source &&
            same_size_req && !request.has_rect && host.dest_x == 0 && host.dest_y == 0 &&
            !source.HasPendingClear() &&
            dest.texture.width == source.texture.width && dest.texture.height == source.texture.height &&
            std::find(s.batch.rec_sampled_resolve_keys.begin(),
                      s.batch.rec_sampled_resolve_keys.end(),
                      request.dest_key) == s.batch.rec_sampled_resolve_keys.end();
        if (can_inline_msaa) {
          const bool disc_sh = IsSquareShadowSize(host.dest_width, host.dest_height);
          s.FlushRecordedPass(disc_sh, false, false, dest.texture);
          ++s.prof_inline_res;
        } else if (s.use_fp16_msaa_resolve) {
          if (!s.ResolvePass(source, dest, -1, evidence)) return false;
          ++s.prof_fp16_res;
        } else {
          s.EndDrawPass();
          s.EndBlitEncoder();
          MTLRenderPassDescriptor* rp = s.FreshAuxRp();
          rp.colorAttachments[0].texture = source.texture;
          rp.colorAttachments[0].resolveTexture = dest.texture;
          rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
          rp.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
          id<MTLRenderCommandEncoder> enc = [s.batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
          if (enc) s.batch.cmd_buf_encoded = true;
          [enc endEncoding];
          ++s.prof_rp;
        }
        const auto copies = ResolveCopies(s.render_mode.scale, {0, 0, dest.width, dest.height}, 0, 0);
        if (copies.size() > 1) {
          id<MTLBlitCommandEncoder> blit = s.BlitEncoder();
          const double d_ax_x = double(dtw) / double(dest.width);
          const double d_ax_y = double(dth) / double(dest.height);
          for (size_t i = 1; i < copies.size(); ++i) {
            const auto& g = copies[i];
            if (g.source.right <= g.source.left || g.source.bottom <= g.source.top) continue;
            const uint32_t sx = std::min(dtw - 1u, uint32_t(std::lround(g.source.left * d_ax_x)));
            const uint32_t sy = std::min(dth - 1u, uint32_t(std::lround(g.source.top * d_ax_y)));
            const uint32_t dx = std::min(dtw - 1u, uint32_t(std::lround(g.dest_x * d_ax_x)));
            const uint32_t dy = std::min(dth - 1u, uint32_t(std::lround(g.dest_y * d_ax_y)));
            const uint32_t cw = std::min({uint32_t(std::lround((g.source.right - g.source.left) * d_ax_x)), dtw - sx, dtw - dx});
            const uint32_t ch = std::min({uint32_t(std::lround((g.source.bottom - g.source.top) * d_ax_y)), dth - sy, dth - dy});
            if (cw == 0u || ch == 0u) continue;
            [blit copyFromTexture:dest.texture
                      sourceSlice:0 sourceLevel:0
                     sourceOrigin:MTLOriginMake(sx, sy, 0)
                       sourceSize:MTLSizeMake(cw, ch, 1)
                        toTexture:dest.texture
                 destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(dx, dy, 0)];
          }
        }
      } else {
        id<MTLBlitCommandEncoder> blit = s.BlitEncoder();
        const uint32_t stw = source.tex_w ? source.tex_w : source.desc.width;
        const uint32_t sth = source.tex_h ? source.tex_h : source.desc.height;
        const double s_ax_x = double(stw) / double(source.desc.width);
        const double s_ax_y = double(sth) / double(source.desc.height);
        const double d_ax_x = double(dtw) / double(host.dest_width);
        const double d_ax_y = double(dth) / double(host.dest_height);
        for (const GapCopy& g : ResolveCopies(s.render_mode.scale, box, host.dest_x, host.dest_y)) {
          if (g.source.right <= g.source.left || g.source.bottom <= g.source.top) continue;
          const uint32_t sx = std::min(stw - 1u, uint32_t(std::lround(g.source.left * s_ax_x)));
          const uint32_t sy = std::min(sth - 1u, uint32_t(std::lround(g.source.top * s_ax_y)));
          const uint32_t dx = std::min(dtw - 1u, uint32_t(std::lround(g.dest_x * d_ax_x)));
          const uint32_t dy = std::min(dth - 1u, uint32_t(std::lround(g.dest_y * d_ax_y)));
          const uint32_t cw = std::min({uint32_t(std::lround((g.source.right - g.source.left) * s_ax_x)), stw - sx, dtw - dx});
          const uint32_t ch = std::min({uint32_t(std::lround((g.source.bottom - g.source.top) * s_ax_y)), sth - sy, dth - dy});
          if (cw == 0u || ch == 0u) continue;
          [blit copyFromTexture:source.texture
                    sourceSlice:0 sourceLevel:0
                   sourceOrigin:MTLOriginMake(sx, sy, 0)
                     sourceSize:MTLSizeMake(cw, ch, 1)
                      toTexture:dest.texture
               destinationSlice:0 destinationLevel:0
              destinationOrigin:MTLOriginMake(dx, dy, 0)];
        }
      }
    }

    source.last_use = dest.last_use = s.batch.sequence;
    dest.content_defined = true;
    fence = s.batch.sequence;
    ++s.batch.operations;
    ++s.operations;
    if (s.midframe_kick_draws > 0 && s.frame_kicks < 3u && s.batch.draws_in_batch >= s.midframe_kick_draws) {
      s.Reclaim(s.completion->Completed());
      if (s.batches_in_flight.size() < 6u) {
        if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
        ++s.frame_kicks;
        ++s.prof_kicks;
      }
    }
    evidence = fmt::format("{{\"resolved\":true,\"fence\":{},\"source\":{},\"dest\":{}}}",
                           fence, request.source_key, request.dest_key);
    return true;
  }
}

bool Backend::PreparePipelines(std::string& evidence) {
  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-prepare-owner");
  if (!state_->EnsureGraphics(evidence)) return false;
  evidence = "{\"prepared\":true,\"backend\":\"Native/Metal3\"}";
  return true;
}

bool Backend::PrecompilePipeline(const PipelineDesc& desc, bool& present, std::string& evidence) {
  present = false;
  if (!state_->graphics_ready || !desc.elements) return MetalError(evidence, "native-precompile-not-prepared");
  PipelineDesc d = desc;
  d.state[8] = state_->PipelineSamples(d.state[8]);
  const auto res = state_->pipeline_set.Precompile(MetalPipelineKey(d), d, present);
  if (!res.ok) return MetalError(evidence, res.reason, res.code);
  evidence = fmt::format("{{\"precompiled\":true,\"present\":{}}}", present);
  return true;
}

bool Backend::PostPipeline(const PipelineDesc& desc) {
  if (!state_->graphics_ready || !desc.elements) return false;
  PipelineDesc d = desc;
  d.state[8] = state_->PipelineSamples(d.state[8]);
  return state_->pipeline_set.Post(MetalPipelineKey(d), std::move(d), true, false);
}

void Backend::PrefetchPipelines(const std::vector<DrawRequest>& requests) {
  auto& s = *state_;
  s.prefetched_batch = requests.data();
  s.prefetched_next = 0;
  s.prefetched_keys.assign(requests.size(), {});
  for (size_t i = 0; i < requests.size(); ++i) {
    const auto& r = requests[i];
    const bool skip_take = (r.pipeline_take == DrawRequest::PipelineTake::kSkip);
    if ((r.pipeline_take != DrawRequest::PipelineTake::kPrefetch && !skip_take) || !r.elements) continue;
    auto color = s.surfaces.find(r.color_key), depth = s.surfaces.find(r.depth_key);
    const bool has_color = color != s.surfaces.end();
    const bool has_depth = (r.depth_enable || r.stencil_enable) && depth != s.surfaces.end();
    if (!has_color && !has_depth) continue;
    if (skip_take && State::SkipHeals(has_color ? color->second : depth->second)) continue;
    const uint32_t samples = has_color ? color->second.desc.samples : depth->second.desc.samples;
    const uint64_t layout_id = r.layout_id ? r.layout_id : ElementsId(*r.elements);
    std::array<uint32_t, 21> words{};
    if (!DrawStateWords(r, samples, has_depth, has_color, words)) continue;
    const uint64_t key = MetalPipelineKey(r.vs, r.ps, layout_id, words);
    s.prefetched_keys[i] = {key, samples, has_depth, has_color};
    auto keyed = words;
    keyed[8] = s.PipelineSamples(keyed[8]);
    const uint64_t posted = (keyed == words) ? key : MetalPipelineKey(r.vs, r.ps, layout_id, keyed);
    if (auto it = s.pipelines.find(posted); it != s.pipelines.end() && it->second) continue;
    PostPipeline(PipelineDesc{r.vs, r.ps, r.elements, layout_id, words});
  }
}

std::vector<PipelineDesc> Backend::PipelineDescs() {
  std::vector<PipelineDesc> out;
  for (const auto& [_, d] : state_->pipeline_descs) out.push_back(d);
  return out;
}

std::string Backend::PipelineList() {
  std::string out = "[";
  for (const auto& [key, d] : state_->pipeline_descs) {
    if (out.size() > 1) out += ",";
    out += fmt::format("{{\"key\":\"{:016x}\",\"vs\":\"{}\",\"ps\":\"{}\"}}",
                       PipelineKey(d.vs.key, d.ps.key, d.layout_id, d.state), d.vs.key, d.ps.key);
  }
  return out + "]";
}

std::string Backend::PipelineSummary() {
  return state_->pipeline_set.Summary() +
         fmt::format(",\"metal_draws\":{},\"metal_render_passes\":{}",
                     state_->total_draws, state_->total_passes);
}

// UMA Shared texture upload: direct CPU replaceRegion(), ZERO staging buffer, ZERO render pass breaks!
bool Backend::UploadSampled(const DrawTexture& t, std::string& evidence) {
  profile::Timer profile(profile::kEngineTexture);
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-upload-owner-or-state");
  const uint32_t subresources = t.levels * (t.cube ? 6u : 1u);
  if (t.resolved || !t.width || !t.height || !t.levels || t.levels > 13 || t.width > 8192 || t.height > 8192 ||
      t.data.size() != subresources)
    return MetalError(evidence, "native-upload-texture-description");
  const bool decode_bc = !s.supports_bc && IsBcTextureFormat(t.format);
  const MTLPixelFormat fmt = decode_bc ? MTLPixelFormatRGBA8Unorm : MetalPixelFormat(t.format);
  if (fmt == MTLPixelFormatInvalid) return MetalError(evidence, "native-upload-texture-format");

  uint64_t total_bytes = 0;
  for (uint32_t i = 0; i < subresources; ++i) {
    const LevelRows rows = RowsOfLevel(t.format, t.width, t.height, i % t.levels);
    if (t.data[i].size() != size_t(rows.rows) * rows.row_bytes)
      return MetalError(evidence, "native-upload-texture-data-size");
    total_bytes += t.data[i].size();
  }

  auto& entry = s.sampled[t.key];
  const bool recreate = !entry.texture || entry.layout != t.layout || entry.format != t.format ||
                        entry.width != t.width || entry.height != t.height ||
                        entry.levels != t.levels || entry.cube != t.cube;
  if (!recreate && entry.version >= t.version) {
    evidence = fmt::format("{{\"uploaded\":false,\"skipped\":true,\"key\":{}}}", t.key);
    return true;
  }
  // v21.0: Only hash on actual re-uploads (!recreate) — eliminates wasted P-core DRAM scans during streaming!
  uint64_t new_hash = 0;
  if (s.use_tex_dedup && !recreate) {
    new_hash = uint64_t(t.format) ^ (uint64_t(t.width) << 16) ^ (uint64_t(t.height) << 32) ^ (uint64_t(subresources) << 48);
    for (uint32_t i = 0; i < subresources; ++i) {
      new_hash = FastHashBytes64(new_hash, t.data[i].data(), t.data[i].size());
    }
    s.prof_hash_bytes += total_bytes;
    if (entry.content_hash != 0 && entry.content_hash == new_hash) {
      entry.version = t.version;
      ++s.prof_tex_dedup;
      evidence = fmt::format("{{\"uploaded\":false,\"dedup\":true,\"key\":{}}}", t.key);
      return true;
    }
  }

  @autoreleasepool {
    const bool was_private = entry.texture && (entry.texture.storageMode == MTLStorageModePrivate);
    // Hybrid Static/Dynamic: large or mipmapped first-time textures go Private (optimal GPU tiling);
    // small textures and any texture updated again move onto a 3-slot Shared ring (ZERO allocs & ZERO residency commits).
    const bool want_private = s.use_private_tex && recreate && !entry.is_dynamic &&
                              (total_bytes >= 65536 || t.levels > 1);
    const bool busy = !recreate && (s.InFlight(entry.last_use) || (s.batch_open && entry.last_use == s.batch.sequence));

    auto allocTex = [&](bool is_priv) -> id<MTLTexture> {
      MTLTextureDescriptor* d = [MTLTextureDescriptor new];
      d.textureType = t.cube ? MTLTextureTypeCube : MTLTextureType2D;
      d.pixelFormat = fmt;
      d.width = t.width;
      d.height = t.height;
      d.mipmapLevelCount = t.levels;
      d.arrayLength = 1;
      d.storageMode = is_priv ? MTLStorageModePrivate : MTLStorageModeShared;
      if (is_priv) s.ApplyLosslessCompression(d);
      const bool need_view = !s.use_lossless_tex && (!s.use_lazy_afbc || (s.swizzled_sampled_keys.count(t.key) != 0));
      d.usage = need_view ? (MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView) : MTLTextureUsageShaderRead;
      return [s.device newTextureWithDescriptor:d];
    };

    if (recreate) {
      if (entry.texture) {
        uint64_t max_use = entry.last_use;
        for (const auto& sl : entry.ring) max_use = std::max(max_use, sl.last_use);
        entry.last_use = max_use;
        if (s.InFlight(max_use) || (s.batch_open && max_use == s.batch.sequence)) {
          s.retired_sampled.push_back(std::move(entry));
          ++s.sampled_retired;
        } else {
          s.UntrackResidency(entry.texture);
          s.UntrackSwizzleViews(entry.views);
          for (const auto& sl : entry.ring) {
            s.UntrackResidency(sl.texture);
            s.UntrackSwizzleViews(sl.views);
          }
        }
      }
      entry = State::Sampled{};
      profile::Timer create_time(profile::kEngineTextureCreate);
      const bool need_view_new = !s.use_lossless_tex && (!s.use_lazy_afbc || (s.swizzled_sampled_keys.count(t.key) != 0));
      entry.texture = allocTex(want_private);
      if (!entry.texture) {
        s.sampled.erase(t.key);
        return MetalError(evidence, "native-metal-texture-create");
      }
      entry.gpu_id = entry.texture.gpuResourceID;
      entry.has_pfv = need_view_new;
      s.TrackResidency(entry.texture);
      entry.format = t.format;
      entry.width = t.width;
      entry.height = t.height;
      entry.levels = t.levels;
      entry.layout = t.layout;
      entry.cube = t.cube;
      entry.decoded_bc = decode_bc;
      entry.is_dynamic = !want_private;
    } else if (was_private || busy) {
      const bool need_view_new = !s.use_lossless_tex && (!s.use_lazy_afbc || (s.swizzled_sampled_keys.count(t.key) != 0));
      entry.is_dynamic = true;
      size_t free_idx = entry.ring.size();
      for (size_t ri = 0; ri < entry.ring.size(); ++ri) {
        const auto& sl = entry.ring[ri];
        if (sl.texture && sl.texture.storageMode == MTLStorageModeShared &&
            !s.InFlight(sl.last_use) && (!s.batch_open || sl.last_use != s.batch.sequence)) {
          free_idx = ri;
          break;
        }
      }
      if (free_idx < entry.ring.size()) {
        State::Sampled::RingSlot prev{entry.texture, entry.gpu_id, std::move(entry.views), entry.last_use, entry.has_pfv};
        entry.texture = entry.ring[free_idx].texture;
        entry.gpu_id = entry.ring[free_idx].gpu_id;
        entry.has_pfv = entry.ring[free_idx].has_pfv;
        entry.views = std::move(entry.ring[free_idx].views);
        entry.last_use = 0;
        entry.ring[free_idx] = std::move(prev);
      } else if (entry.ring.size() < 3) {
        id<MTLTexture> fresh = allocTex(false);
        if (!fresh) return MetalError(evidence, "native-metal-texture-ring-create");
        s.TrackResidency(fresh);
        entry.ring.push_back({entry.texture, entry.gpu_id, std::move(entry.views), entry.last_use, entry.has_pfv});
        entry.texture = fresh;
        entry.gpu_id = fresh.gpuResourceID;
        entry.has_pfv = need_view_new;
        entry.views = SwizzleViews{};
        entry.last_use = 0;
      } else {
        id<MTLTexture> fresh = allocTex(false);
        if (!fresh) return MetalError(evidence, "native-metal-texture-spill-create");
        s.TrackResidency(fresh);
        State::Sampled retired;
        retired.texture = entry.texture;
        retired.gpu_id = entry.gpu_id;
        retired.views = std::move(entry.views);
        retired.last_use = entry.last_use;
        s.retired_sampled.push_back(std::move(retired));
        ++s.sampled_retired;
        entry.texture = fresh;
        entry.gpu_id = fresh.gpuResourceID;
        entry.has_pfv = need_view_new;
        entry.views = SwizzleViews{};
        entry.last_use = 0;
      }
    }

    if (entry.texture.storageMode == MTLStorageModePrivate) {
      const char* reason = nullptr;
      if (!s.OpenBatch(reason)) return MetalError(evidence, reason);
      auto align256 = [](size_t n) { return (n + 255) & ~size_t(255); };
      size_t staged_bytes = 0;
      for (uint32_t i = 0; i < subresources; ++i) {
        const uint32_t level = i % t.levels;
        const uint32_t lw = std::max(t.width >> level, 1u);
        const uint32_t lh = std::max(t.height >> level, 1u);
        const LevelRows rows = RowsOfLevel(t.format, t.width, t.height, level);
        const size_t img_bytes = decode_bc ? (size_t(lw) * lh * 4u) : (size_t(rows.rows) * rows.row_bytes);
        staged_bytes += align256(img_bytes);
      }
      State::UploadPage* page = nullptr;
      size_t base = 0;
      if (!s.Upload(staged_bytes, page, base)) return MetalError(evidence, "native-metal-tex-staging");
      id<MTLBlitCommandEncoder> pblit = s.PreBlitEncoder();
      if (!pblit) return MetalError(evidence, "native-metal-pre-blit-encoder");
      size_t cur_off = 0;
      for (uint32_t i = 0; i < subresources; ++i) {
        const uint32_t level = i % t.levels;
        const uint32_t face = i / t.levels;
        const uint32_t lw = std::max(t.width >> level, 1u);
        const uint32_t lh = std::max(t.height >> level, 1u);
        const LevelRows rows = RowsOfLevel(t.format, t.width, t.height, level);
        const uint8_t* src_bytes = t.data[i].data();
        NSUInteger row_bytes = rows.row_bytes;
        NSUInteger img_bytes = size_t(rows.rows) * rows.row_bytes;
        if (decode_bc) {
          DecodeBcToRgba8(t.format, src_bytes, lw, lh, rows.row_bytes, s.bc_decode_scratch);
          src_bytes = s.bc_decode_scratch.data();
          row_bytes = size_t(lw) * 4u;
          img_bytes = size_t(lw) * lh * 4u;
        }
        std::memcpy(page->mapped + base + cur_off, src_bytes, img_bytes);
        [pblit copyFromBuffer:page->buffer
                 sourceOffset:(base + cur_off)
            sourceBytesPerRow:row_bytes
          sourceBytesPerImage:img_bytes
                   sourceSize:MTLSizeMake(lw, lh, 1)
                    toTexture:entry.texture
             destinationSlice:(t.cube ? face : 0)
             destinationLevel:level
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        cur_off += align256(img_bytes);
      }
      entry.version = t.version;
      entry.content_hash = new_hash;
      entry.last_use = s.batch.sequence;
      entry.written_seq = s.batch.sequence;
      ++s.prof_priv_tex;
    } else {
      for (uint32_t i = 0; i < subresources; ++i) {
        const uint32_t level = i % t.levels;
        const uint32_t face = i / t.levels;
        const uint32_t lw = std::max(t.width >> level, 1u);
        const uint32_t lh = std::max(t.height >> level, 1u);
        const LevelRows rows = RowsOfLevel(t.format, t.width, t.height, level);
        const uint8_t* src_bytes = t.data[i].data();
        NSUInteger row_bytes = rows.row_bytes;
        NSUInteger img_bytes = size_t(rows.rows) * rows.row_bytes;
        if (decode_bc) {
          DecodeBcToRgba8(t.format, src_bytes, lw, lh, rows.row_bytes, s.bc_decode_scratch);
          src_bytes = s.bc_decode_scratch.data();
          row_bytes = size_t(lw) * 4u;
          img_bytes = size_t(lw) * lh * 4u;
        }
        if (t.cube) {
          [entry.texture replaceRegion:MTLRegionMake2D(0, 0, lw, lh)
                           mipmapLevel:level
                                 slice:face
                             withBytes:src_bytes
                           bytesPerRow:row_bytes
                         bytesPerImage:img_bytes];
        } else {
          [entry.texture replaceRegion:MTLRegionMake2D(0, 0, lw, lh)
                           mipmapLevel:level
                             withBytes:src_bytes
                           bytesPerRow:row_bytes];
        }
      }
      entry.version = t.version;
      entry.content_hash = new_hash;
      entry.last_use = 0;
    }
  }

  profile::Count(profile::kUploadBytes, total_bytes);
  ++s.prof_tex_up;
  ++s.operations;
  evidence = fmt::format("{{\"uploaded\":true,\"key\":{},\"bytes\":{}}}", t.key, total_bytes);
  return true;
}

// UMA Shared 4-slot ring vertex/index buffer upload: ZERO blit encoder, ZERO render pass breaks!
bool Backend::UploadBuffer(const BufferUpload& u, std::string& evidence) {
  profile::Timer profile(profile::kEngineBuffer);
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-upload-owner-or-state");
  if (!u.key || !u.bytes || u.ranges.empty() || u.bytes > (uint32_t(64) << 20))
    return MetalError(evidence, "native-upload-buffer-description");

  uint64_t range_bytes = 0;
  for (const auto& [offset, data] : u.ranges) {
    if (data.empty() || offset > u.bytes || data.size() > u.bytes - offset)
      return MetalError(evidence, "native-upload-buffer-range");
    range_bytes += data.size();
  }

  auto& b = s.buffers[u.key];
  const bool create = !b.buffer || b.bytes != u.bytes;
  if (!create && b.version >= u.version) {
    evidence = fmt::format("{{\"uploaded\":false,\"skipped\":true,\"key\":{}}}", u.key);
    return true;
  }

  @autoreleasepool {
    if (create) {
      if (u.ranges.size() != 1 || u.ranges[0].first != 0 || u.ranges[0].second.size() != u.bytes) {
        if (!b.buffer) s.buffers.erase(u.key);
        return MetalError(evidence, "native-upload-buffer-partial-create");
      }
      if (b.buffer) {
        uint64_t max_use = b.last_use;
        for (const auto& sl : b.ring) max_use = std::max(max_use, sl.last_use);
        if (s.InFlight(max_use) || (s.batch_open && max_use == s.batch.sequence)) {
          b.last_use = max_use;
          s.retired_buffers.push_back(std::move(b));
          ++s.buffers_retired;
        } else {
          ++s.buffers_released;
        }
        b = State::Buffer{};
      }
      const MTLResourceOptions vb_opts = s.use_upload_wc
          ? (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined)
          : MTLResourceStorageModeShared;
      b.buffer = [s.device newBufferWithLength:u.bytes options:vb_opts];
      if (!b.buffer) {
        s.buffers.erase(u.key);
        return MetalError(evidence, "native-metal-buffer-create");
      }
      b.bytes = u.bytes;
      b.version = 0;
      b.last_use = 0;
      ++s.buffers_created;
    }

    const bool busy = !create && (s.InFlight(b.last_use) || (s.batch_open && b.last_use == s.batch.sequence));
    const bool full_update = (u.ranges.size() == 1 && u.ranges[0].first == 0 && u.ranges[0].second.size() == u.bytes);

    if (!busy) {
      auto* dst = static_cast<uint8_t*>([b.buffer contents]);
      for (const auto& [offset, data] : u.ranges) {
        std::memcpy(dst + offset, data.data(), data.size());
      }
    } else if (full_update) {
      size_t free_idx = b.ring.size();
      for (size_t ri = 0; ri < b.ring.size(); ++ri) {
        const auto& sl = b.ring[ri];
        if (sl.buffer && !s.InFlight(sl.last_use) && (!s.batch_open || sl.last_use != s.batch.sequence)) {
          free_idx = ri;
          break;
        }
      }
      if (free_idx < b.ring.size()) {
        State::Buffer::RingSlot prev{b.buffer, b.last_use};
        b.buffer = b.ring[free_idx].buffer;
        b.ring[free_idx] = std::move(prev);
      } else if (b.ring.size() < 4) {
        const MTLResourceOptions vb_opts = s.use_upload_wc
            ? (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined)
            : MTLResourceStorageModeShared;
        id<MTLBuffer> fresh = [s.device newBufferWithLength:u.bytes options:vb_opts];
        if (!fresh) return MetalError(evidence, "native-metal-buffer-ring-create");
        b.ring.push_back({b.buffer, b.last_use});
        b.buffer = fresh;
      } else {
        // All 4 ring slots busy: copy via fresh buffer & safely retire old one until GPU finishes
        const MTLResourceOptions vb_opts = s.use_upload_wc
            ? (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined)
            : MTLResourceStorageModeShared;
        id<MTLBuffer> fresh = [s.device newBufferWithLength:u.bytes options:vb_opts];
        if (!fresh) return MetalError(evidence, "native-metal-buffer-spill-create");
        State::Buffer retired;
        retired.buffer = b.buffer;
        retired.bytes = b.bytes;
        retired.last_use = b.last_use;
        s.retired_buffers.push_back(std::move(retired));
        ++s.buffers_retired;
        b.buffer = fresh;
      }
      std::memcpy([b.buffer contents], u.ranges[0].second.data(), u.bytes);
    } else {
      // Partial sub-range update on an in-flight buffer: blit from upload page so earlier draws see old bytes!
      const char* reason = nullptr;
      if (!s.OpenBatch(reason)) return MetalError(evidence, reason);
      State::UploadPage* page = nullptr;
      size_t page_off = 0;
      if (!s.Upload(range_bytes, page, page_off)) return MetalError(evidence, "native-upload-buffer-page");
      id<MTLBlitCommandEncoder> blit = s.BlitEncoder();
      size_t at = page_off;
      for (const auto& [offset, data] : u.ranges) {
        std::memcpy(page->mapped + at, data.data(), data.size());
        [blit copyFromBuffer:page->buffer sourceOffset:at toBuffer:b.buffer destinationOffset:offset size:data.size()];
        at += data.size();
      }
      b.last_use = s.batch.sequence;
    }

    b.version = u.version;
    if (!busy || full_update) b.last_use = 0;
  }

  profile::Count(profile::kUploadBytes, range_bytes);
  profile::Count(profile::kBufferUploadBytes, range_bytes);
  profile::Count(profile::kBufferUploads, 1);
  ++s.buffer_uploads;
  ++s.prof_buf_up;
  ++s.operations;
  evidence = fmt::format("{{\"uploaded\":true,\"key\":{},\"bytes\":{}}}", u.key, u.bytes);
  return true;
}

bool Backend::ReleaseBuffer(uint64_t key, std::string& evidence) {
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id())
    return MetalError(evidence, "native-buffer-release-owner");
  if (auto it = s.buffers.find(key); it != s.buffers.end()) {
    uint64_t max_use = it->second.last_use;
    for (const auto& sl : it->second.ring) max_use = std::max(max_use, sl.last_use);
    it->second.last_use = max_use;
    if (s.InFlight(max_use) || (s.batch_open && max_use == s.batch.sequence)) {
      s.retired_buffers.push_back(std::move(it->second));
      ++s.buffers_retired;
    } else {
      ++s.buffers_released;
    }
    s.buffers.erase(it);
  }
  evidence = fmt::format("{{\"released\":true,\"key\":{}}}", key);
  return true;
}

bool Backend::DrawIndexed(const DrawRequest& r, uint64_t& fence, std::string& evidence) {
  fence = 0;
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-draw-owner-or-state");

  const State::PrefetchedKey* prefetched = nullptr;
  if (s.prefetched_batch) {
    if (&r == s.prefetched_batch + s.prefetched_next) prefetched = &s.prefetched_keys[s.prefetched_next];
    if (!prefetched || ++s.prefetched_next == s.prefetched_keys.size()) s.prefetched_batch = nullptr;
  }

  State::Surface *color = nullptr, *depth = nullptr;
  if (!r.depth_only || r.color_key) {
    if (s.batch.draw_color_surf && s.batch.draw_color_surf->desc.key == r.color_key) {
      color = s.batch.draw_color_surf;
    } else {
      auto it = s.surfaces.find(r.color_key);
      if (it == s.surfaces.end() || it->second.desc.format != SurfaceFormat::Color8888)
        return MetalError(evidence, "native-draw-color-surface-unknown");
      color = &it->second;
    }
  }
  if (r.depth_enable || r.stencil_enable) {
    if (s.batch.draw_depth_surf && s.batch.draw_depth_surf->desc.key == r.depth_key) {
      depth = s.batch.draw_depth_surf;
    } else {
      auto it = s.surfaces.find(r.depth_key);
      if (it == s.surfaces.end() || it->second.desc.format != SurfaceFormat::DepthStencil)
        return MetalError(evidence, "native-draw-depth-surface");
      depth = &it->second;
    }
    if (color && (depth->desc.samples != color->desc.samples || depth->desc.width < color->desc.width ||
                  depth->desc.height < color->desc.height || depth->tex_w < color->tex_w ||
                  depth->tex_h < color->tex_h))
      return MetalError(evidence, "native-draw-depth-surface");
  }

  // v16 Fixed TBDR Sticky Depth: ONLY keep depth when ALREADY attached to the active render pass
  // with the SAME color target (never falsely attach 1280x720 depth to new 256x256/128x128 color-only passes!).
  if (!depth && color && s.IsDrawPassActive() && s.batch.draw_color_surf == color &&
      s.batch.draw_depth_surf && !s.batch.draw_depth_surf->HasPendingClear() &&
      s.batch.draw_depth_surf->desc.samples == color->desc.samples &&
      s.batch.draw_depth_surf->desc.width >= color->desc.width &&
      s.batch.draw_depth_surf->desc.height >= color->desc.height &&
      s.batch.draw_depth_surf->tex_w >= color->tex_w &&
      s.batch.draw_depth_surf->tex_h >= color->tex_h) {
    depth = s.batch.draw_depth_surf;
    ++s.prof_kept_d;
  }
  if (!color && r.depth_only && depth && s.IsDrawPassActive() &&
      s.batch.draw_depth_surf == depth && s.batch.draw_color_surf &&
      s.batch.draw_color_surf->desc.samples == depth->desc.samples &&
      s.batch.draw_color_surf->desc.width == depth->desc.width &&
      s.batch.draw_color_surf->desc.height == depth->desc.height &&
      s.batch.draw_color_surf->tex_w == depth->tex_w &&
      s.batch.draw_color_surf->tex_h == depth->tex_h) {
    color = s.batch.draw_color_surf;
    ++s.prof_kept_c;
  }

  if (r.depth_only && !depth) return MetalError(evidence, "native-draw-depth-only-without-depth");
  if (r.vs.key.empty() || (!r.depth_only && r.ps.key.empty())) return MetalError(evidence, "native-draw-shaders");
  const auto& target = color ? *color : *depth;
  // v23.17 Round-Robin NPC shadows (128x128 50%/frame) + legacy halfrate
  if (!IsNpcShadowSize(target.desc.width, target.desc.height)) s.skip_cur_npc_shadow = false;
  if ((s.ShouldSkipShadowThisFrame() && IsSquareShadowSize(target.desc.width, target.desc.height)) ||
      (s.skip_cur_npc_shadow && IsNpcShadowSize(target.desc.width, target.desc.height))) {
    uint16_t vs_cm = 0, ps_cm = 0;
    if (!ApplyDrawConstants(r.vs_constants, r.vs_constants_delta, s.vs_block, vs_cm) ||
        !ApplyDrawConstants(r.ps_constants, r.ps_constants_delta, s.ps_block, ps_cm))
      return MetalError(evidence, "native-draw-constants");
    for (uint32_t m = vs_cm; m; m &= m - 1) ++s.vs_chunk_gen[std::countr_zero(m)];
    for (uint32_t m = ps_cm; m; m &= m - 1) ++s.ps_chunk_gen[std::countr_zero(m)];
    for (const auto& t : r.textures) {
      if (!t.resolved && !t.data.empty()) {
        if (!UploadSampled(t, evidence)) return false;
      }
    }
    ++s.prof_sh_half_draws;
    fence = s.batch_open ? s.batch.sequence : (s.next_sequence - 1);
    if (r.want_evidence) evidence = fmt::format("{{\"drawn\":true,\"halfrate_shadow\":true,\"fence\":{}}}", fence);
    else evidence.clear();
    return true;
  }
  if (!r.index_count || !r.elements || r.elements->empty() || r.streams.empty() || r.streams.size() > 8)
    return MetalError(evidence, "native-draw-vertex-input");
  for (const auto& e : *r.elements)
    if (e.slot >= r.streams.size() || !r.streams[e.slot].stride) return MetalError(evidence, "native-draw-vertex-element");
  if (!s.EnsureGraphics(evidence)) return false;

  const uint64_t layout_id = r.layout_id ? r.layout_id : ElementsId(*r.elements);
  std::array<uint32_t, 21> state_words{};
  auto words = [&] { return DrawStateWords(r, target.desc.samples, depth != nullptr, color != nullptr, state_words); };
  const bool keyed = prefetched && prefetched->key && prefetched->samples == target.desc.samples &&
                     prefetched->depth == (depth != nullptr) && prefetched->color == (color != nullptr);
  if (!keyed && !words()) return MetalError(evidence, "native-draw-topology-uncovered");
  const uint64_t key = keyed ? prefetched->key : MetalPipelineKey(r.vs, r.ps, layout_id, state_words);
  MetalPipelineObj* p = nullptr;
  bool created = false;
  bool skip_draw = false;
  if (key == s.last_pso_key && s.last_pso_ptr) {
    p = s.last_pso_ptr;
  } else if (auto pit = s.pipelines.find(key); pit != s.pipelines.end() && pit->second) {
    p = static_cast<MetalPipelineObj*>(pit->second.get());
    s.last_pso_key = key;
    s.last_pso_ptr = p;
  } else {
    created = true;
    if (keyed && !words()) return MetalError(evidence, "native-draw-topology-uncovered");
    const PipelineDesc desc{r.vs, r.ps, r.elements, layout_id, state_words};
    const uint64_t triple = TripleKey(r.vs.key, r.ps.key, layout_id);
    auto policy = r.pipeline_take;
    if (policy == DrawRequest::PipelineTake::kSkip && !State::SkipHeals(target))
      policy = DrawRequest::PipelineTake::kPrefetch;
    auto take = s.pipeline_set.Take(key, triple, policy);
    skip_draw = take.skip;
    if (take.post) s.pipeline_set.Post(key, PipelineDesc(desc), false, false);
    PipelineSet::Pipeline made = std::move(take.pipeline);
    if (!skip_draw) {
      s.pipeline_origins[key] = take.origin ? take.origin : "created";
      if (!made) {
        const auto t0 = std::chrono::steady_clock::now();
        const auto res = s.MakeGraphicsPipeline(desc, made);
        if (!res.ok) return MetalError(evidence, res.reason, res.code);
        const auto us = uint32_t(std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now() - t0).count());
        s.pipeline_create_us[key] = us;
        s.pipeline_origins[key] = s.pipeline_set.NoteCreated(take, triple, us);
      }
      s.pipeline_worlds[key] = WorldKey();
      s.pipeline_descs.emplace(key, desc);
      p = static_cast<MetalPipelineObj*>(made.get());
      s.pipelines[key] = std::move(made);
      s.last_pso_key = key;
      s.last_pso_ptr = p;
    }
  }

  uint16_t vs_cm = 0, ps_cm = 0;
  if (!ApplyDrawConstants(r.vs_constants, r.vs_constants_delta, s.vs_block, vs_cm) ||
      !ApplyDrawConstants(r.ps_constants, r.ps_constants_delta, s.ps_block, ps_cm))
    return MetalError(evidence, "native-draw-constants");
  for (uint32_t m = vs_cm; m; m &= m - 1) ++s.vs_chunk_gen[std::countr_zero(m)];
  for (uint32_t m = ps_cm; m; m &= m - 1) ++s.ps_chunk_gen[std::countr_zero(m)];

  // Upload any inline textures (UMA Shared: never breaks active render pass!)
  for (const auto& t : r.textures) {
    if (!t.resolved && !t.data.empty()) {
      if (!UploadSampled(t, evidence)) return false;
    }
  }
  if (skip_draw) return true;
  if (s.use_cull_dead_draws && p && !p->writes_color && !p->depth_write && !p->stencil_enable) {
    ++s.prof_dead_draws;
    fence = s.batch_open ? s.batch.sequence : (s.next_sequence - 1);
    if (r.want_evidence) evidence = fmt::format("{{\"drawn\":true,\"culled_dead\":true,\"fence\":{}}}", fence);
    else evidence.clear();
    return true;
  }

  if (color && !s.MaterializeBorrowedStage(color->desc.key, true, false, evidence)) return false;
  bool fullscreen_discard_c = false;
  if (color && color->alias_count > 0) {
    const bool is_aux_or_sh = IsSquareShadowSize(color->desc.width, color->desc.height) ||
                              IsAuxBloomSize(color->desc.width, color->desc.height);
    const bool can_fs_swap = s.use_swap_resolve && is_aux_or_sh && !depth &&
        color->desc.samples == 1 && color->alias_count > 0 && !color->HasPendingClear() &&
        p && !p->blending_enabled && p->writes_color && !p->has_discard && r.index_count <= 6u &&
        (!s.IsDrawPassActive() || s.batch.draw_color_surf != color);
    if (can_fs_swap && s.TrySwapAliasedSurface(*color)) {
      fullscreen_discard_c = true;
    } else if (!s.MaterializeAliasedResolves(color->desc.key, false, evidence, true)) {
      return false;
    }
  }
  const char* reason = nullptr;
  const bool is_sh_target = IsSquareShadowSize(target.desc.width, target.desc.height);
  const bool pre_scene_kick = s.batch_open && s.saw_shadow_draw_in_batch && !is_sh_target &&
                              target.desc.width >= 640u && target.desc.height >= 360u &&
                              s.frame_kicks < 3u && s.batch.draws_in_batch >= 16u;
  const bool midpass_kick = s.batch_open && s.eff_msaa_cap == 1u && !s.use_deferred_pass &&
                            s.midpass_kick_draws > 0u && s.frame_kicks < 3u &&
                            s.batch.draw_pass_active && color && depth &&
                            color->desc.samples == 1u && color->desc.width >= 640u && color->desc.height >= 360u &&
                            s.batch.draws_in_batch >= s.midpass_kick_draws;
  if (s.batch_open && s.frame_kicks < 3u &&
      (pre_scene_kick || midpass_kick || (s.midframe_kick_draws > 0 && s.batch.draws_in_batch >= s.midframe_kick_draws))) {
    const void* next_cptr = color ? (__bridge const void*)color->texture : nullptr;
    const void* next_dptr = depth ? (__bridge const void*)depth->texture : nullptr;
    const bool will_switch = !s.IsDrawPassActive() ||
        s.batch.draw_color_ptr != next_cptr || s.batch.draw_depth_ptr != next_dptr ||
        (color && color->pending_clear_color) ||
        (depth && (depth->pending_clear_depth || depth->pending_clear_stencil));
    if (will_switch || midpass_kick) {
      s.Reclaim(s.completion->Completed());
      if (s.batches_in_flight.size() < 6u) {
        if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
        s.saw_shadow_draw_in_batch = false;
        ++s.frame_kicks;
        ++s.prof_kicks;
      }
    }
  }
  if (is_sh_target) s.saw_shadow_draw_in_batch = true;
  if (!s.OpenBatch(reason)) return MetalError(evidence, reason);
  s.EndBlitEncoder();

  {
    // Prepare shared constants + collect texture/sampler bindings for Tier 2 Argument Buffers
    auto shared = r.shared_constants;
    std::memset(shared.data(), 0, 256);
    std::memset(shared.data() + 288, 0, 32);
    const auto& scale = s.render_mode.scale;
    const uint32_t tw = target.tex_w ? target.tex_w : target.desc.width;
    const uint32_t th = target.tex_h ? target.tex_h : target.desc.height;
    const double ax_x = double(tw) / double(target.desc.width);
    const double ax_y = double(th) / double(target.desc.height);
    const float inv_scale[2]{float(1.0 / (scale.x * ax_x)), float(1.0 / (scale.y * ax_y))};
    std::memcpy(shared.data() + 280, inv_scale, 8);

    const bool use_rset = s.has_residency_set;
    std::array<__unsafe_unretained id<MTLTexture>, 24> bound_textures{};
    uint32_t bound_tex_count = 0;
    ArgGroupSlice arg_slice;
    std::array<uint32_t, 20> draw_resolved_keys{};
    uint32_t draw_resolved_count = 0;

    if (r.textures.empty()) {
      arg_slice.buffer = s.static_fallback_arg_buf;
      arg_slice.off0 = 512;
      arg_slice.off2 = 256;
      arg_slice.off3 = 768;
      arg_slice.has_cube = false;
    } else {
      MTLResourceID slot_tex2d_id[21];
      MTLResourceID slot_cube_id[21];
      MTLResourceID slot_smp_id[21];
      uint32_t mask2d = 0, maskCube = 0, maskSmp = 0;

      const int eff_tier_now = s.cached_eff_tier;
      for (const auto& t : r.textures) {
        if (t.reg >= 20) return MetalError(evidence, "native-draw-texture-register");
        __unsafe_unretained id<MTLTexture> view = nil;
        MTLResourceID view_rid{};
        bool view_created = false;
        bool needs_hazard_track = !use_rset;
        uint32_t tex_levels = 1u;
        const bool non_ident = (t.component_mapping != kIdentityMapping);
        if (t.resolved) {
          needs_hazard_track = true;
          auto it = s.textures.find(t.key);
          if (it == s.textures.end() || !it->second.content_defined || !it->second.texture)
            return MetalError(evidence, "native-draw-resolve-texture-undefined");
          if (non_ident) {
            if (!s.use_lossless_tex && !it->second.has_pfv) {
              if (it->second.alias_surface_key != 0) {
                if (!s.MaterializeAliasedResolves(it->second.alias_surface_key, false, evidence)) return false;
              } else {
                if (!s.PromoteSwizzleCapable(it->second.owned_texture, it->second.views, it->second.last_use, true, t.key, evidence))
                  return false;
                it->second.owned_gpu_id = it->second.owned_texture.gpuResourceID;
                it->second.owned_has_pfv = true;
                it->second.texture = it->second.owned_texture;
                it->second.gpu_id = it->second.owned_gpu_id;
                it->second.has_pfv = true;
              }
            }
            view = it->second.views.GetWithId(it->second.texture, it->second.gpu_id, t.component_mapping, view_rid, &view_created);
          } else {
            view = it->second.texture;
            view_rid = it->second.gpu_id;
          }
          it->second.last_use = s.batch.sequence;
          if (it->second.alias_surface_key != 0) {
            if (auto sit = s.surfaces.find(it->second.alias_surface_key); sit != s.surfaces.end()) {
              sit->second.last_use = s.batch.sequence;
            }
          }
          if (draw_resolved_count < draw_resolved_keys.size()) draw_resolved_keys[draw_resolved_count++] = t.key;
        } else {
          auto it = s.sampled.find(t.key);
          if (it == s.sampled.end() || it->second.version < t.version || !it->second.texture)
            return MetalError(evidence, "native-draw-sampled-copy-stale");
          if (non_ident) {
            if (!s.use_lossless_tex && !it->second.has_pfv) {
              if (!s.PromoteSwizzleCapable(it->second.texture, it->second.views, it->second.last_use, false, t.key, evidence))
                return false;
              it->second.gpu_id = it->second.texture.gpuResourceID;
              it->second.has_pfv = true;
            }
            view = it->second.views.GetWithId(it->second.texture, it->second.gpu_id, t.component_mapping, view_rid, &view_created);
          } else {
            view = it->second.texture;
            view_rid = it->second.gpu_id;
          }
          tex_levels = it->second.levels;
          if (it->second.written_seq == s.batch.sequence) needs_hazard_track = true;
          it->second.last_use = s.batch.sequence;
        }
        if (view_created) s.TrackResidency(view);
        if (s.diag_1x1_tex) {
          view = s.fallback_tex[t.cube ? 2 : 0];
          view_rid = s.fallback_tex_id[t.cube ? 2 : 0];
        }
        const uint32_t slot = t.reg + 1u;
        if (t.cube) {
          slot_cube_id[slot] = view_rid;
          maskCube |= (1u << slot);
        } else {
          slot_tex2d_id[slot] = view_rid;
          mask2d |= (1u << slot);
        }
        if (needs_hazard_track && bound_tex_count < bound_textures.size()) bound_textures[bound_tex_count++] = view;

        slot_smp_id[slot] = s.GetSamplerId(t, eff_tier_now, tex_levels);
        maskSmp |= (1u << slot);

        const uint32_t img_off = (t.reg < 16) ? ((t.cube ? 128u : 0u) + t.reg * 4u) : (288u + (t.reg - 16u) * 4u);
        const uint32_t smp_off = (t.reg < 16) ? (192u + t.reg * 4u) : (304u + (t.reg - 16u) * 4u);
        std::memcpy(shared.data() + img_off, &slot, 4);
        std::memcpy(shared.data() + smp_off, &slot, 4);
      }

      ArgGroupKey arg_key;
      arg_key.words[0] = uint64_t(mask2d) | (uint64_t(maskCube) << 32);
      arg_key.words[1] = uint64_t(maskSmp);
      arg_key.count = 2;
      for (uint32_t m = mask2d; m; m &= m - 1) arg_key.words[arg_key.count++] = slot_tex2d_id[std::countr_zero(m)]._impl;
      for (uint32_t m = maskCube; m; m &= m - 1) arg_key.words[arg_key.count++] = slot_cube_id[std::countr_zero(m)]._impl;
      for (uint32_t m = maskSmp; m; m &= m - 1) arg_key.words[arg_key.count++] = slot_smp_id[std::countr_zero(m)]._impl;

      if (s.batch.has_last_arg && arg_key == s.batch.last_arg_key) {
        arg_slice = s.batch.last_arg_slice;
      } else if (auto it = s.batch.arg_groups.find(arg_key); it != s.batch.arg_groups.end()) {
        arg_slice = it->second;
        s.batch.has_last_arg = true;
        s.batch.last_arg_key = arg_key;
        s.batch.last_arg_slice = arg_slice;
      } else {
        const bool has_cube = (maskCube != 0);
        const size_t arg_bytes = has_cube ? 768u : 512u;
        State::UploadPage* apage = nullptr;
        size_t aoff = 0;
        if (!s.Upload(arg_bytes, apage, aoff)) return MetalError(evidence, "native-metal-argbuf-upload");
        auto* dst0 = reinterpret_cast<MTLResourceID*>(apage->mapped + aoff + 0);
        std::memcpy(dst0, s.default_set0_ids.data(), 256);
        for (uint32_t m = mask2d; m; m &= m - 1) { const uint32_t sl = std::countr_zero(m); dst0[sl] = slot_tex2d_id[sl]; }
        if (has_cube) {
          auto* dst2 = reinterpret_cast<MTLResourceID*>(apage->mapped + aoff + 256);
          std::memcpy(dst2, s.default_set2_ids.data(), 256);
          for (uint32_t m = maskCube; m; m &= m - 1) { const uint32_t sl = std::countr_zero(m); dst2[sl] = slot_cube_id[sl]; }
        }
        const size_t off3 = has_cube ? 512u : 256u;
        auto* dst3 = reinterpret_cast<MTLResourceID*>(apage->mapped + aoff + off3);
        std::memcpy(dst3, s.default_set3_ids.data(), 256);
        for (uint32_t m = maskSmp; m; m &= m - 1) { const uint32_t sl = std::countr_zero(m); dst3[sl] = slot_smp_id[sl]; }
        arg_slice.buffer = apage->buffer;
        arg_slice.off0 = aoff;
        arg_slice.off2 = has_cube ? (aoff + 256u) : 256u;
        arg_slice.off3 = aoff + off3;
        arg_slice.has_cube = has_cube;
        s.batch.arg_groups.emplace(arg_key, arg_slice);
        s.batch.has_last_arg = true;
        s.batch.last_arg_key = arg_key;
        s.batch.last_arg_slice = arg_slice;
      }
    }

    // Allocate constants + inline vertex/index data in one contiguous UMA slice
    // v23.12: Exact SPIR-V max_reg 64B-aligned trimmed copies + 16x256B chunk dirty tracking!
    auto align64 = [](size_t n) { return (n + 63) & ~size_t(63); };
    const uint16_t vs_req = s.use_trim_const ? p->vs_const_bytes : uint16_t(4096u);
    const uint16_t ps_req = s.use_trim_const ? p->ps_const_bytes : uint16_t(4096u);
    const uint32_t vs_chunks = (uint32_t(vs_req) + 255u) >> 8;
    const uint32_t ps_chunks = (uint32_t(ps_req) + 255u) >> 8;
    bool vs_reuse = s.use_smart_const && (s.batch.vs_constants != 0) && (s.batch.vs_uploaded_bytes >= vs_req);
    if (vs_reuse) {
      for (uint32_t c = 0; c < vs_chunks; ++c) {
        if (s.batch.vs_uploaded_chunk_gen[c] != s.vs_chunk_gen[c]) { vs_reuse = false; break; }
      }
    }
    const bool need_ps = !p->depth_only;
    bool ps_reuse = !need_ps || (s.use_smart_const && (s.batch.ps_constants != 0) && (s.batch.ps_uploaded_bytes >= ps_req));
    if (need_ps && ps_reuse) {
      for (uint32_t c = 0; c < ps_chunks; ++c) {
        if (s.batch.ps_uploaded_chunk_gen[c] != s.ps_chunk_gen[c]) { ps_reuse = false; break; }
      }
    }
    const bool sh_reuse = s.use_smart_const && (s.batch.last_shared_gpu != 0) &&
                          (std::memcmp(s.batch.last_shared.data(), shared.data(), 512) == 0);
    if (vs_reuse) ++s.prof_vs_skip;
    if (ps_reuse) ++s.prof_ps_skip;
    if (sh_reuse) ++s.prof_sh_skip;
    size_t bytes = 0;
    const size_t vs_at = bytes; if (!vs_reuse) bytes += vs_req;
    const size_t ps_at = bytes; if (!ps_reuse) bytes += ps_req;
    const size_t sh_at = bytes; if (!sh_reuse) bytes += 512;
    bool need_page = (bytes > 0);
    std::array<size_t, 8> inline_off{};
    for (size_t i = 0; i < r.streams.size(); ++i) {
      inline_off[i] = bytes;
      if (!r.streams[i].key) {
        need_page = true;
        bytes = align64(bytes + r.streams[i].data.size());
      }
    }
    const size_t idx_at = bytes;
    const size_t idx_bytes = size_t(r.index_count) * (r.index32 ? 4u : 2u);
    if (!r.index_key) {
      if (r.indices.size() < idx_bytes) return MetalError(evidence, "native-draw-indices");
      need_page = true;
      bytes += idx_bytes;
    }

    State::UploadPage* page = nullptr;
    size_t base = 0;
    uint8_t* cpu = nullptr;
    uint64_t gpu_base = 0;
    if (need_page) {
      if (!s.Upload(bytes, page, base)) return MetalError(evidence, "native-draw-upload");
      cpu = page->mapped + base;
      gpu_base = page->gpu_address + base;
      if (!vs_reuse) {
        std::memcpy(cpu + vs_at, s.vs_block.data(), vs_req);
        s.batch.vs_constants = gpu_base + vs_at;
        s.batch.vs_uploaded_bytes = vs_req;
        for (uint32_t c = 0; c < vs_chunks; ++c) s.batch.vs_uploaded_chunk_gen[c] = s.vs_chunk_gen[c];
        s.prof_const_bytes += vs_req;
      }
      if (!ps_reuse) {
        std::memcpy(cpu + ps_at, s.ps_block.data(), ps_req);
        s.batch.ps_constants = gpu_base + ps_at;
        s.batch.ps_uploaded_bytes = ps_req;
        for (uint32_t c = 0; c < ps_chunks; ++c) s.batch.ps_uploaded_chunk_gen[c] = s.ps_chunk_gen[c];
        s.prof_const_bytes += ps_req;
      }
      if (!sh_reuse) {
        std::memcpy(cpu + sh_at, shared.data(), 512);
        std::memcpy(s.batch.last_shared.data(), shared.data(), 512);
        s.batch.last_shared_gpu = gpu_base + sh_at;
      }
    }
    const uint64_t push_constants[3]{s.batch.vs_constants, s.batch.ps_constants, s.batch.last_shared_gpu};

    std::array<__unsafe_unretained id<MTLBuffer>, 8> streams{};
    std::array<NSUInteger, 8> stream_offsets{}, stream_strides{};
    for (size_t i = 0; i < r.streams.size(); ++i) {
      const auto& st = r.streams[i];
      stream_strides[i] = st.stride;
      if (st.key) {
        auto it = s.buffers.find(st.key);
        if (it == s.buffers.end() || !st.bytes || st.offset > it->second.bytes ||
            st.bytes > it->second.bytes - st.offset)
          return MetalError(evidence, "native-draw-stream-buffer");
        streams[i] = it->second.buffer;
        stream_offsets[i] = st.offset;
        it->second.last_use = s.batch.sequence;
      } else {
        streams[i] = page->buffer;
        stream_offsets[i] = base + inline_off[i];
        if (!st.data.empty()) std::memcpy(cpu + inline_off[i], st.data.data(), st.data.size());
      }
    }

    __unsafe_unretained id<MTLBuffer> idx_buf = nil;
    NSUInteger idx_off = 0;
    if (r.index_key) {
      auto it = s.buffers.find(r.index_key);
      if (it == s.buffers.end() || r.index_offset > it->second.bytes || idx_bytes > it->second.bytes - r.index_offset)
        return MetalError(evidence, "native-draw-index-buffer");
      idx_buf = it->second.buffer;
      idx_off = r.index_offset;
      it->second.last_use = s.batch.sequence;
    } else {
      idx_buf = page->buffer;
      idx_off = base + idx_at;
      std::memcpy(cpu + idx_at, r.indices.data(), idx_bytes);
    }

    // Flush depth pending clear if physical or logical dimensions differ from color target
    if (depth && (depth->pending_clear_depth || depth->pending_clear_stencil) &&
        (depth->desc.width != target.desc.width || depth->desc.height != target.desc.height ||
         depth->tex_w != target.tex_w || depth->tex_h != target.tex_h)) {
      s.FlushPendingClear(*depth);
    }
    const bool clear_c = color && color->pending_clear_color;
    const bool clear_d = depth && depth->pending_clear_depth;
    const bool clear_s = depth && depth->pending_clear_stencil;

    const void* cptr = color ? (__bridge const void*)color->texture : nullptr;
    const void* dptr = depth ? (__bridge const void*)depth->texture : nullptr;
    if (s.IsDrawPassActive() &&
        (s.batch.draw_color_ptr != cptr || s.batch.draw_depth_ptr != dptr || clear_c || clear_d || clear_s)) {
      s.EndDrawPass();
    }

    const HostViewport host = ViewportInHost(scale, r.viewport);
    const MTLViewport vp{double(host.x) * ax_x, double(host.y) * ax_y,
                         double(host.width) * ax_x, double(host.height) * ax_y,
                         double(r.viewport[4]), double(r.viewport[5])};
    const int32_t log_l = std::clamp(scale.X(r.scissor[0]), 0, int32_t(target.desc.width));
    const int32_t log_t = std::clamp(scale.Y(r.scissor[1]), 0, int32_t(target.desc.height));
    const int32_t log_r = std::clamp(scale.X(r.scissor[2]), log_l, int32_t(target.desc.width));
    const int32_t log_b = std::clamp(scale.Y(r.scissor[3]), log_t, int32_t(target.desc.height));
    const bool scaled_rt = (tw != target.desc.width || th != target.desc.height);
    const int32_t left = scaled_rt ? std::clamp(int32_t(std::lround(log_l * ax_x)), 0, int32_t(tw)) : log_l;
    const int32_t top = scaled_rt ? std::clamp(int32_t(std::lround(log_t * ax_y)), 0, int32_t(th)) : log_t;
    const int32_t right = scaled_rt ? std::clamp(int32_t(std::lround(log_r * ax_x)), left, int32_t(tw)) : log_r;
    const int32_t bottom = scaled_rt ? std::clamp(int32_t(std::lround(log_b * ax_y)), top, int32_t(th)) : log_b;
    const uint32_t sw = uint32_t(std::max(0, right - left));
    const uint32_t sh = uint32_t(std::max(0, bottom - top));

    if (color) color->last_use = s.batch.sequence;
    if (depth) {
      depth->last_use = s.batch.sequence;
      if (r.stencil_enable && sw > 0 && sh > 0) {
        s.batch.pass_stencil_used = true;
        depth->has_stencil_data = true;
      }
    }

    RecordedDraw rd;
    rd.p = p;
    rd.vp = vp;
    rd.sc = {NSUInteger(left), NSUInteger(top), NSUInteger(sw), NSUInteger(sh)};
    rd.blend_factor = r.blend_factor;
    rd.stencil_ref = r.stencil_ref;
    rd.arg_slice = arg_slice;
    rd.push_constants[0] = push_constants[0];
    rd.push_constants[1] = push_constants[1];
    rd.push_constants[2] = push_constants[2];
    rd.stream_count = uint32_t(r.streams.size());
    rd.streams = streams;
    rd.stream_offsets = stream_offsets;
    rd.stream_strides = stream_strides;
    rd.idx_buf = idx_buf;
    rd.idx_off = idx_off;
    rd.index_count = r.index_count;
    rd.base_vertex = r.base_vertex;
    rd.topology = (r.topology == Topology::kTriangleStrip) ? 1u : 0u;
    rd.index32 = r.index32;

    if (s.use_deferred_pass) {
      if (!s.batch.rec_active) {
        s.batch.rec_active = true;
        s.batch.draw_color_ptr = cptr;
        s.batch.draw_depth_ptr = dptr;
        s.batch.draw_color_surf = color;
        s.batch.draw_depth_surf = depth;
        s.batch.rec_clear_c = clear_c;
        s.batch.rec_clear_d = clear_d;
        s.batch.rec_clear_s = clear_s;
        if (clear_c) { s.batch.rec_clear_color = color->clear_color_val; color->pending_clear_color = false; }
        if (clear_d) { s.batch.rec_clear_depth = depth->clear_depth_val; depth->pending_clear_depth = false; }
        if (clear_s) { s.batch.rec_clear_stencil = depth->clear_stencil_val; depth->pending_clear_stencil = false; }
      }
      if (sw > 0 && sh > 0) {
        for (uint32_t ti = 0; ti < bound_tex_count; ++ti) s.AddRecResource(bound_textures[ti]);
        for (uint32_t ri = 0; ri < draw_resolved_count; ++ri) {
          const uint32_t rk = draw_resolved_keys[ri];
          if (std::find(s.batch.rec_sampled_resolve_keys.begin(),
                        s.batch.rec_sampled_resolve_keys.end(), rk) == s.batch.rec_sampled_resolve_keys.end()) {
            s.batch.rec_sampled_resolve_keys.push_back(rk);
          }
        }
        s.batch.rec_draws.push_back(rd);
      }
    } else {
      if (!s.batch.draw_pass_active) {
        @autoreleasepool {
          if (!s.rp_draw) s.rp_draw = [MTLRenderPassDescriptor renderPassDescriptor];
          MTLRenderPassDescriptor* rp = s.rp_draw;
          if (color) {
            rp.colorAttachments[0].texture = color->texture;
            rp.colorAttachments[0].resolveTexture = nil;
            rp.colorAttachments[0].loadAction = clear_c ? MTLLoadActionClear
                                              : (fullscreen_discard_c ? MTLLoadActionDontCare : MTLLoadActionLoad);
            rp.colorAttachments[0].storeAction = MTLStoreActionUnknown;
            if (clear_c) {
              rp.colorAttachments[0].clearColor = MTLClearColorMake(
                  color->clear_color_val[0], color->clear_color_val[1],
                  color->clear_color_val[2], color->clear_color_val[3]);
              color->pending_clear_color = false;
            }
          } else {
            rp.colorAttachments[0].texture = nil;
            rp.colorAttachments[0].resolveTexture = nil;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
          }
          if (depth) {
            rp.depthAttachment.texture = depth->texture;
            rp.depthAttachment.loadAction = clear_d ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.depthAttachment.storeAction = MTLStoreActionUnknown;
            if (clear_d) { rp.depthAttachment.clearDepth = depth->clear_depth_val; depth->pending_clear_depth = false; }
            rp.stencilAttachment.texture = depth->texture;
            const bool eff_nd_clear_s = clear_s || depth->stencil_is_zero_lazy;
            rp.stencilAttachment.loadAction = eff_nd_clear_s ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.stencilAttachment.storeAction = MTLStoreActionUnknown;
            if (clear_s) { rp.stencilAttachment.clearStencil = depth->clear_stencil_val; depth->pending_clear_stencil = false; depth->stencil_is_zero_lazy = false; }
            else if (depth->stencil_is_zero_lazy) { rp.stencilAttachment.clearStencil = 0; depth->stencil_is_zero_lazy = false; }
          } else {
            rp.depthAttachment.texture = nil;
            rp.depthAttachment.loadAction = MTLLoadActionDontCare;
            rp.depthAttachment.storeAction = MTLStoreActionDontCare;
            rp.stencilAttachment.texture = nil;
            rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
            rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
          }
          s.EndBlitEncoder();
          s.batch.render_enc = [s.batch.cmd_buf renderCommandEncoderWithDescriptor:rp];
          if (!s.batch.render_enc) return MetalError(evidence, "native-metal-render-encoder");
          s.batch.cmd_buf_encoded = true;
          s.batch.draw_pass_active = true;
          s.batch.pass_stencil_used = clear_s;
          s.batch.draw_color_ptr = cptr;
          s.batch.draw_depth_ptr = dptr;
          s.batch.draw_color_surf = color;
          s.batch.draw_depth_surf = depth;
          s.ResetBoundState();
          [s.batch.render_enc setVertexBuffer:s.static_fallback_arg_buf offset:0 atIndex:1];
          [s.batch.render_enc setFragmentBuffer:s.static_fallback_arg_buf offset:0 atIndex:1];
          if (s.use_imp_cache) s.enc_imp.Bind(s.batch.render_enc);
          ++s.prof_rp;
          ++s.total_passes;
          if (!use_rset) {
            s.UseResourceInPass(s.static_fallback_arg_buf, MTLResourceUsageRead);
            for (unsigned fi = 0; fi < 3; ++fi) s.UseResourceInPass(s.fallback_tex[fi], MTLResourceUsageRead);
          }
        }
      }
      if (!use_rset) {
        for (const auto& up : s.batch.pages) s.UseResourceInPass(up.buffer, MTLResourceUsageRead);
      }
      for (uint32_t ti = 0; ti < bound_tex_count; ++ti) s.UseResourceInPass(bound_textures[ti], MTLResourceUsageRead);
      if (sw > 0 && sh > 0) {
        s.EncodeOneDraw(s.batch.render_enc, rd, s.use_imp_cache && s.enc_imp.ready);
      }
    }
  }

  fence = s.batch.sequence;
  ++s.operations;
  ++s.prof_draws;
  ++s.total_draws;
  ++s.frame_draws_count;
  ++s.batch.draws_in_batch;
  if (++s.batch.operations >= kBatchOperationsMax && !s.CloseBatch(reason))
    return MetalError(evidence, reason);
  if (r.want_evidence) {
    evidence = fmt::format("{{\"drawn\":true,\"backend\":\"Native/Metal3\",\"fence\":{},\"samples\":{},\"pipeline_created\":{}}}",
                           fence, target.desc.samples, created);
  } else {
    evidence.clear();
  }
  return true;
}

bool Backend::ReadTexture(uint32_t key, std::vector<uint8_t>& rgba, uint32_t& width,
                          uint32_t& height, std::string& evidence) {
  rgba.clear(); width = height = 0;
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-read-owner-or-state");
  const char* reason = nullptr;
  if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
  auto it = s.textures.find(key);
  if (it == s.textures.end() || !it->second.texture || !it->second.content_defined)
    return MetalError(evidence, "native-read-texture-unknown");
  auto& tex = it->second;
  const uint32_t rw = uint32_t(tex.texture.width), rh = uint32_t(tex.texture.height);
  const size_t bytes = size_t(rw) * rh * 4;
  @autoreleasepool {
    id<MTLBuffer> buf = [s.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [s.queue commandBuffer];
    if (!buf || !cb) return MetalError(evidence, "native-metal-readback-alloc");
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex.texture sourceSlice:0 sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(rw, rh, 1)
                 toBuffer:buf destinationOffset:0 destinationBytesPerRow:rw * 4u destinationBytesPerImage:bytes];
    [blit endEncoding];
    const uint64_t seq = s.next_sequence;
    if (!s.SubmitCommandBuffer(cb, seq, reason)) return MetalError(evidence, reason);
    if (!s.completion->WaitFor(seq, kWaitBudget)) return MetalError(evidence, "native-read-wait");
    tex.last_use = seq;
    width = rw; height = rh;
    const auto* ptr = static_cast<const uint8_t*>([buf contents]);
    rgba.assign(ptr, ptr + bytes);
  }
  evidence = fmt::format("{{\"read\":true,\"key\":{},\"size\":[{},{}]}}", key, width, height);
  return true;
}

bool Backend::ReadSampled(uint32_t key, uint32_t level, std::vector<uint8_t>& rows_out, TextureFormat& format,
                          uint32_t& width, uint32_t& height, uint32_t& row_bytes_out, std::string& evidence) {
  rows_out.clear(); format = TextureFormat::kUnknown; width = height = row_bytes_out = 0;
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-read-owner-or-state");
  const char* reason = nullptr;
  if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
  auto it = s.sampled.find(key);
  if (it == s.sampled.end() || !it->second.texture || level >= it->second.levels)
    return MetalError(evidence, "native-read-sampled-unknown");
  auto& copy = it->second;
  const uint32_t lw = std::max(copy.width >> level, 1u);
  const uint32_t lh = std::max(copy.height >> level, 1u);
  const TextureFormat eff_fmt = copy.decoded_bc ? TextureFormat::kR8G8B8A8Unorm : copy.format;
  const LevelRows rows = RowsOfLevel(eff_fmt, copy.width, copy.height, level);
  const size_t bytes = size_t(rows.rows) * rows.row_bytes;
  @autoreleasepool {
    id<MTLBuffer> buf = [s.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [s.queue commandBuffer];
    if (!buf || !cb) return MetalError(evidence, "native-metal-readback-alloc");
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:copy.texture sourceSlice:0 sourceLevel:level
             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(lw, lh, 1)
                 toBuffer:buf destinationOffset:0 destinationBytesPerRow:rows.row_bytes destinationBytesPerImage:bytes];
    [blit endEncoding];
    const uint64_t seq = s.next_sequence;
    if (!s.SubmitCommandBuffer(cb, seq, reason)) return MetalError(evidence, reason);
    if (!s.completion->WaitFor(seq, kWaitBudget)) return MetalError(evidence, "native-read-wait");
    copy.last_use = seq;
    format = eff_fmt; width = lw; height = lh; row_bytes_out = rows.row_bytes;
    const auto* ptr = static_cast<const uint8_t*>([buf contents]);
    rows_out.assign(ptr, ptr + bytes);
  }
  evidence = fmt::format("{{\"read\":true,\"key\":{},\"level\":{}}}", key, level);
  return true;
}

bool Backend::ReadSurface(uint32_t key, uint64_t after_fence, std::vector<uint8_t>& rgba,
                          uint32_t& width, uint32_t& height, std::string& evidence) {
  rgba.clear(); width = height = 0;
  auto& s = *state_;
  if (!s.ready || s.owner_thread != rex::thread::current_thread_system_id() ||
      s.operation_poisoned || s.unproved_execution)
    return MetalError(evidence, "native-read-surface-owner-or-state");
  const char* reason = nullptr;
  if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
  auto it = s.surfaces.find(key);
  if (it == s.surfaces.end() || !it->second.texture) return MetalError(evidence, "native-read-surface-unknown");
  auto& surf = it->second;
  if (surf.desc.format != SurfaceFormat::Color8888 || surf.desc.samples != 1)
    return MetalError(evidence, "native-read-surface-format");
  if (!after_fence || after_fence >= s.next_sequence || surf.last_use != after_fence)
    return MetalError(evidence, "native-read-surface-fence");
  if (!s.completion->WaitFor(after_fence, kWaitBudget)) return MetalError(evidence, "native-read-surface-wait");
  if (surf.HasPendingClear()) {
    if (!s.OpenBatch(reason)) return MetalError(evidence, reason);
    s.FlushPendingClear(surf);
    if (!s.CloseBatch(reason)) return MetalError(evidence, reason);
    if (!s.completion->WaitFor(surf.last_use, kWaitBudget)) return MetalError(evidence, "native-read-surface-wait");
  }
  const uint32_t w = uint32_t(surf.texture.width), h = uint32_t(surf.texture.height);
  const size_t bytes = size_t(w) * h * 4;
  @autoreleasepool {
    id<MTLBuffer> buf = [s.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [s.queue commandBuffer];
    if (!buf || !cb) return MetalError(evidence, "native-metal-readback-alloc");
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:surf.texture sourceSlice:0 sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                 toBuffer:buf destinationOffset:0 destinationBytesPerRow:w * 4u destinationBytesPerImage:bytes];
    [blit endEncoding];
    const uint64_t seq = s.next_sequence;
    if (!s.SubmitCommandBuffer(cb, seq, reason)) return MetalError(evidence, reason);
    if (!s.completion->WaitFor(seq, kWaitBudget)) return MetalError(evidence, "native-read-surface-wait");
    surf.last_use = seq;
    width = w; height = h;
    const auto* ptr = static_cast<const uint8_t*>([buf contents]);
    rgba.assign(ptr, ptr + bytes);
  }
  evidence = fmt::format("{{\"read\":true,\"key\":{},\"size\":[{},{}]}}", key, w, h);
  return true;
}

}  // namespace gpu::metal

namespace gpu {
std::unique_ptr<Backend> CreateMetalBackend(std::shared_ptr<FailureChannel> failures) {
  return std::make_unique<metal::Backend>(std::move(failures));
}
}  // namespace gpu

#endif  // __APPLE__ && TARGET_OS_IPHONE
