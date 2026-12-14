#!/usr/bin/env python3
"""Automated idempotent iOS + Apple A19 patcher for Naruto: Rise of a Ninja."""
from pathlib import Path
import re
import shutil
import struct

MACH_VM_IOS_SHIM = r'''#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <mach/mach.h>
#include <mach/vm_map.h>
static inline kern_return_t mach_vm_region(
    vm_map_t target_task, mach_vm_address_t* address, mach_vm_size_t* size,
    vm_region_flavor_t flavor, vm_region_info_t info,
    mach_msg_type_number_t* infoCnt, mach_port_t* object_name) {
  vm_address_t addr = (vm_address_t)(*address);
  vm_size_t sz = (vm_size_t)(*size);
  kern_return_t kr = vm_region_64(target_task, &addr, &sz, flavor, info, infoCnt, object_name);
  *address = (mach_vm_address_t)addr;
  *size = (mach_vm_size_t)sz;
  return kr;
}
static inline kern_return_t mach_vm_allocate(
    vm_map_t target_task, mach_vm_address_t* address, mach_vm_size_t size, int flags) {
  vm_address_t addr = (vm_address_t)(*address);
  kern_return_t kr = vm_allocate(target_task, &addr, (vm_size_t)size, flags);
  *address = (mach_vm_address_t)addr;
  return kr;
}
static inline kern_return_t mach_vm_deallocate(
    vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size) {
  return vm_deallocate(target_task, (vm_address_t)address, (vm_size_t)size);
}
static inline kern_return_t mach_vm_protect(
    vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size,
    boolean_t set_maximum, vm_prot_t new_protection) {
  return vm_protect(target_task, (vm_address_t)address, (vm_size_t)size,
                    set_maximum, new_protection);
}
static inline kern_return_t mach_vm_read_overwrite(
    vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size,
    mach_vm_address_t data, mach_vm_size_t* outsize) {
  vm_size_t out = 0;
  kern_return_t kr = vm_read_overwrite(target_task, (vm_address_t)address,
                                       (vm_size_t)size, (vm_address_t)data, &out);
  if (outsize) *outsize = (mach_vm_size_t)out;
  return kr;
}
#else
#include <mach/mach_vm.h>
#endif'''

IOS_SHM_SHIM = r'''#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#if !defined(_WIN32)
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#if defined(__APPLE__) && TARGET_OS_IPHONE
#ifdef MAP_JIT
#undef MAP_JIT
#endif
#define MAP_JIT 0
#endif
static inline int rex_ios_shm_open(const char* name, int oflag, mode_t mode) {
#if defined(__APPLE__) && TARGET_OS_IPHONE
  (void)name;
  (void)oflag;
  (void)mode;
  const char* tmp = std::getenv("TMPDIR");
  if (!tmp || !tmp[0]) tmp = "/tmp";
  char tmpl[1024];
  std::snprintf(tmpl, sizeof(tmpl), "%s/rex_guest_mem_XXXXXX", tmp);
  int fd = ::mkstemp(tmpl);
  if (fd >= 0) ::unlink(tmpl);
  return fd;
#else
  return ::shm_open(name, oflag, mode);
#endif
}
static inline int rex_ios_shm_unlink(const char* name) {
#if defined(__APPLE__) && TARGET_OS_IPHONE
  (void)name;
  return 0;
#else
  return ::shm_unlink(name);
#endif
}
#endif
'''

PLUME_IOS_UIKIT_IMPL = r'''
#include "plume_apple.h"

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <pthread.h>
#include <time.h>
#include <unordered_set>

static std::atomic<uint32_t> g_cachedTargetW{0};
static std::atomic<uint32_t> g_cachedTargetH{0};
static std::atomic<float> g_cachedEffScale{2.0f};
static std::atomic<float> g_cachedNativeScale{3.0f};

static CGFloat narutoEffectiveMetalScale(CGFloat baseScale) {
    if (baseScale <= 0.0) baseScale = [[UIScreen mainScreen] nativeScale];
    if (baseScale <= 0.0) baseScale = 1.0;
    const char* envScale = std::getenv("NARUTO_IOS_METAL_SCALE");
    if (envScale && envScale[0]) {
        double v = std::strtod(envScale, nullptr);
        if (v >= 1.0 && v <= 4.0) {
            return (CGFloat)v;
        }
    }
    // Default 1.8x (1573x724 on iPhone 17): exact 1:1 vertical match to 720p, ~20% lighter Present & UI than 2.0x.
    return (baseScale > 1.8) ? 1.8 : baseScale;
}

static void narutoUpdateScaleCacheOnMain(CGRect bounds, CGFloat nativeScale) {
    if (nativeScale <= 0.0) nativeScale = [[UIScreen mainScreen] nativeScale];
    if (nativeScale <= 0.0) nativeScale = 1.0;
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) {
        bounds = [[UIScreen mainScreen] bounds];
    }
    CGFloat eff = narutoEffectiveMetalScale(nativeScale);
    CGFloat lw = std::max(bounds.size.width, bounds.size.height);
    CGFloat lh = std::min(bounds.size.width, bounds.size.height);
    uint32_t tw = static_cast<uint32_t>(std::max<long>(320L, std::lround(lw * eff)));
    uint32_t th = static_cast<uint32_t>(std::max<long>(240L, std::lround(lh * eff)));
    g_cachedTargetW.store(tw, std::memory_order_release);
    g_cachedTargetH.store(th, std::memory_order_release);
    g_cachedEffScale.store(static_cast<float>(eff), std::memory_order_release);
    g_cachedNativeScale.store(static_cast<float>(nativeScale), std::memory_order_release);
}

@interface NarutoIOSMetalView : UIView
@end

@implementation NarutoIOSMetalView
+ (Class)layerClass {
    return [CAMetalLayer class];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat native = [[UIScreen mainScreen] nativeScale];
    if (native <= 0.0) native = self.contentScaleFactor > 0.0 ? self.contentScaleFactor : 1.0;
    narutoUpdateScaleCacheOnMain(self.bounds, native);
    CGFloat scale = narutoEffectiveMetalScale(native);
    CAMetalLayer* layer = (CAMetalLayer*)self.layer;
    layer.opaque = YES;
    layer.contentsScale = scale;
    layer.bounds = CGRectMake(0.0, 0.0, self.bounds.size.width, self.bounds.size.height);
    layer.position = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGSize px = CGSizeMake(std::lround(self.bounds.size.width * scale),
                           std::lround(self.bounds.size.height * scale));
    if (px.width > 0 && px.height > 0) {
        layer.drawableSize = px;
    }
}
@end

namespace plume {
    static inline id bridgeWindowHandle(void* handle) {
#if __has_feature(objc_arc)
        return (__bridge id)handle;
#else
        return (id)handle;
#endif
    }

    static inline const void* bridgeToConstVoid(id obj) {
#if __has_feature(objc_arc)
        return (__bridge const void*)obj;
#else
        return (const void*)obj;
#endif
    }

    static void syncMetalLayerGeometry(CAMetalLayer* layer, CGRect bounds, CGFloat scale) {
        if (!layer) return;
        CGFloat native = [[UIScreen mainScreen] nativeScale];
        if (native <= 0.0) native = (scale > 0.0) ? scale : 1.0;
        if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) {
            bounds = [[UIScreen mainScreen] bounds];
        }
        narutoUpdateScaleCacheOnMain(bounds, native);
        scale = narutoEffectiveMetalScale(native);
        if (layer.delegate && [layer.delegate isKindOfClass:[UIView class]]) {
            UIView* ownerView = (UIView*)layer.delegate;
            if (std::fabs(ownerView.contentScaleFactor - scale) > 0.01) {
                ownerView.contentScaleFactor = scale;
            }
            ownerView.opaque = YES;
        }
        layer.opaque = YES;
        layer.contentsScale = scale;
        layer.bounds = CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height);
        layer.position = CGPointMake(bounds.size.width * 0.5, bounds.size.height * 0.5);
        layer.maximumDrawableCount = 3;
        layer.presentsWithTransaction = NO;
        layer.allowsNextDrawableTimeout = YES;
        CGSize px = CGSizeMake(std::lround(bounds.size.width * scale),
                               std::lround(bounds.size.height * scale));
        if (px.width > 0 && px.height > 0) {
            layer.drawableSize = px;
        }
        const char* envHud = std::getenv("MTL_HUD_ENABLED");
        if (envHud && envHud[0] == '1') {
            SEL setHudSel = NSSelectorFromString(@"setDeveloperHUDProperties:");
            if ([layer respondsToSelector:setHudSel]) {
                NSDictionary* props = @{@"mode": @"default"};
                ((void (*)(id, SEL, id))objc_msgSend)(layer, setHudSel, props);
            }
        }
    }

    static CAMetalLayer* attachOrFindMetalLayerInView(UIView* hostView, CGFloat scale) {
        if (!hostView) return nil;
        if (scale <= 0.0) scale = [[UIScreen mainScreen] nativeScale];
        if (scale <= 0.0) scale = 1.0;

        if ([hostView.layer isKindOfClass:[CAMetalLayer class]]) {
            CAMetalLayer* layer = (CAMetalLayer*)hostView.layer;
            syncMetalLayerGeometry(layer, hostView.bounds, scale);
            return layer;
        }

        for (UIView* sub in [hostView.subviews reverseObjectEnumerator]) {
            if ([sub.layer isKindOfClass:[CAMetalLayer class]]) {
                sub.bounds = CGRectMake(0.0, 0.0, hostView.bounds.size.width, hostView.bounds.size.height);
                sub.center = CGPointMake(hostView.bounds.size.width * 0.5, hostView.bounds.size.height * 0.5);
                sub.contentScaleFactor = narutoEffectiveMetalScale(scale);
                CAMetalLayer* layer = (CAMetalLayer*)sub.layer;
                syncMetalLayerGeometry(layer, sub.bounds, scale);
                return layer;
            }
        }

        CGRect frame = hostView.bounds;
        if (frame.size.width <= 0.0 || frame.size.height <= 0.0) {
            frame = [[UIScreen mainScreen] bounds];
        }
        NarutoIOSMetalView* mv = [[NarutoIOSMetalView alloc] initWithFrame:frame];
        mv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        mv.userInteractionEnabled = NO;
        mv.opaque = YES;
        mv.contentScaleFactor = narutoEffectiveMetalScale(scale);
        CAMetalLayer* layer = (CAMetalLayer*)mv.layer;
        syncMetalLayerGeometry(layer, mv.bounds, scale);
        [hostView addSubview:mv];
        [mv setNeedsLayout];
        [mv layoutIfNeeded];
#if !__has_feature(objc_arc)
        [mv release];
#endif
        return layer;
    }

    static const void* ensureMetalLayerOnMain(const void* handle) {
        if (!handle) return nullptr;
        id obj = bridgeWindowHandle(const_cast<void*>(handle));
        if (!obj) return handle;

        if ([obj isKindOfClass:[CAMetalLayer class]]) {
            CAMetalLayer* layer = (CAMetalLayer*)obj;
            syncMetalLayerGeometry(layer, layer.bounds, layer.contentsScale);
            fprintf(stderr, "[ios_metal] pLayer already CAMetalLayer (%p, drawable=%.0fx%.0f)\n",
                    handle, layer.drawableSize.width, layer.drawableSize.height);
            return handle;
        }

        if ([obj isKindOfClass:[UIWindow class]]) {
            UIWindow* win = (UIWindow*)obj;
            [win makeKeyAndVisible];
            CGFloat scale = win.screen ? win.screen.nativeScale : [[UIScreen mainScreen] nativeScale];
            UIView* hostView = (win.rootViewController && win.rootViewController.view)
                                   ? win.rootViewController.view
                                   : (UIView*)win;
            CAMetalLayer* layer = attachOrFindMetalLayerInView(hostView, scale);
            const void* ptr = bridgeToConstVoid(layer);
            fprintf(stderr, "[ios_metal] UIWindow %p -> CAMetalLayer %p (%.0fx%.0f @%.1fx, drawable=%.0fx%.0f)\n",
                    handle, ptr, hostView.bounds.size.width, hostView.bounds.size.height, scale,
                    layer ? layer.drawableSize.width : 0.0, layer ? layer.drawableSize.height : 0.0);
            return ptr ? ptr : handle;
        }

        if ([obj isKindOfClass:[UIView class]]) {
            UIView* view = (UIView*)obj;
            CGFloat scale = view.contentScaleFactor > 0.0
                                ? view.contentScaleFactor
                                : [[UIScreen mainScreen] nativeScale];
            CAMetalLayer* layer = attachOrFindMetalLayerInView(view, scale);
            const void* ptr = bridgeToConstVoid(layer);
            fprintf(stderr, "[ios_metal] UIView %p -> CAMetalLayer %p (%.0fx%.0f @%.1fx, drawable=%.0fx%.0f)\n",
                    handle, ptr, view.bounds.size.width, view.bounds.size.height, scale,
                    layer ? layer.drawableSize.width : 0.0, layer ? layer.drawableSize.height : 0.0);
            return ptr ? ptr : handle;
        }

        fprintf(stderr, "[ios_metal] unknown pLayer handle %p class=%s\n",
                handle, object_getClassName(obj));
        return handle;
    }

    RenderDeviceVendor getRenderDeviceVendor(uint64_t registryID) {
        (void)registryID;
        return RenderDeviceVendor(0x106B);
    }

    static void queryIOSWindowAttributes(void* windowHandle, CocoaWindowAttributes& out) {
        CGRect bounds = [[UIScreen mainScreen] bounds];
        CGFloat native = [[UIScreen mainScreen] nativeScale];
        if (windowHandle) {
            id obj = bridgeWindowHandle(windowHandle);
            if ([obj isKindOfClass:[UIWindow class]]) {
                UIWindow* win = (UIWindow*)obj;
                bounds = win.bounds;
                if (win.screen) native = win.screen.nativeScale;
            } else if ([obj isKindOfClass:[UIView class]]) {
                UIView* view = (UIView*)obj;
                bounds = view.bounds;
            } else if ([obj isKindOfClass:[CALayer class]]) {
                CALayer* layer = (CALayer*)obj;
                bounds = layer.bounds;
            }
        }
        narutoUpdateScaleCacheOnMain(bounds, native);
        CGFloat scale = narutoEffectiveMetalScale(native);
        out.x = (int)std::lround(bounds.origin.x);
        out.y = (int)std::lround(bounds.origin.y);
        out.width = (int)std::lround(bounds.size.width * scale);
        out.height = (int)std::lround(bounds.size.height * scale);
    }

    static int queryIOSRefreshRate(void* windowHandle) {
        UIScreen* screen = [UIScreen mainScreen];
        if (windowHandle) {
            id obj = bridgeWindowHandle(windowHandle);
            if ([obj isKindOfClass:[UIWindow class]] && ((UIWindow*)obj).screen) {
                screen = ((UIWindow*)obj).screen;
            }
        }
        int rate = (int)[screen maximumFramesPerSecond];
        return (rate > 0 && rate < 60) ? rate : 60;
    }

    static pthread_mutex_t g_liveWindowsMtx = PTHREAD_MUTEX_INITIALIZER;
    static std::unordered_set<const CocoaWindow*>& liveWindowsSet() {
        static std::unordered_set<const CocoaWindow*> s;
        return s;
    }

    CocoaWindow::CocoaWindow(void* window)
        : windowHandle(window), cachedRefreshRate(60) {
        cachedAttributes = {0, 0, 0, 0};
        pthread_mutex_lock(&g_liveWindowsMtx);
        liveWindowsSet().insert(this);
        pthread_mutex_unlock(&g_liveWindowsMtx);
        updateWindowAttributesInternal(true);
        updateRefreshRateInternal(true);
    }

    CocoaWindow::~CocoaWindow() {
        pthread_mutex_lock(&g_liveWindowsMtx);
        liveWindowsSet().erase(this);
        pthread_mutex_unlock(&g_liveWindowsMtx);
    }

    void CocoaWindow::updateWindowAttributesInternal(bool forceSync) {
        CocoaWindow* selfPtr = this;
        auto updateBlock = ^{
            void* wh = nullptr;
            pthread_mutex_lock(&g_liveWindowsMtx);
            bool alive = (liveWindowsSet().count(selfPtr) != 0);
            if (alive) wh = selfPtr->windowHandle;
            pthread_mutex_unlock(&g_liveWindowsMtx);
            if (!alive) return;

            CocoaWindowAttributes attrs{0, 0, 0, 0};
            queryIOSWindowAttributes(wh, attrs);

            pthread_mutex_lock(&g_liveWindowsMtx);
            if (liveWindowsSet().count(selfPtr) != 0) {
                std::lock_guard<std::mutex> lock(selfPtr->attributesMutex);
                selfPtr->cachedAttributes = attrs;
            }
            pthread_mutex_unlock(&g_liveWindowsMtx);
        };
        if ([NSThread isMainThread]) {
            updateBlock();
        } else if (forceSync) {
            dispatch_sync(dispatch_get_main_queue(), updateBlock);
        } else {
            dispatch_async(dispatch_get_main_queue(), updateBlock);
        }
    }

    void CocoaWindow::updateRefreshRateInternal(bool forceSync) {
        CocoaWindow* selfPtr = this;
        auto updateBlock = ^{
            void* wh = nullptr;
            pthread_mutex_lock(&g_liveWindowsMtx);
            bool alive = (liveWindowsSet().count(selfPtr) != 0);
            if (alive) wh = selfPtr->windowHandle;
            pthread_mutex_unlock(&g_liveWindowsMtx);
            if (!alive) return;

            int rate = queryIOSRefreshRate(wh);

            pthread_mutex_lock(&g_liveWindowsMtx);
            if (liveWindowsSet().count(selfPtr) != 0) {
                selfPtr->cachedRefreshRate.store(rate);
            }
            pthread_mutex_unlock(&g_liveWindowsMtx);
        };
        if ([NSThread isMainThread]) {
            updateBlock();
        } else if (forceSync) {
            dispatch_sync(dispatch_get_main_queue(), updateBlock);
        } else {
            dispatch_async(dispatch_get_main_queue(), updateBlock);
        }
    }

    static std::atomic<uint64_t> g_lastAttrsRefreshNs{0};
    static std::atomic<uint64_t> g_lastRateRefreshNs{0};

    void CocoaWindow::getWindowAttributes(CocoaWindowAttributes* attributes) const {
        if (pthread_main_np() != 0) {
            CocoaWindowAttributes attrs{0, 0, 0, 0};
            queryIOSWindowAttributes(windowHandle, attrs);
            std::lock_guard<std::mutex> lock(attributesMutex);
            const_cast<CocoaWindow*>(this)->cachedAttributes = attrs;
            *attributes = attrs;
        } else {
            {
                std::lock_guard<std::mutex> lock(attributesMutex);
                *attributes = cachedAttributes;
            }
            const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            uint64_t prevNs = g_lastAttrsRefreshNs.load(std::memory_order_relaxed);
            if (nowNs - prevNs >= 500000000ULL &&
                g_lastAttrsRefreshNs.compare_exchange_weak(prevNs, nowNs, std::memory_order_relaxed)) {
                const_cast<CocoaWindow*>(this)->updateWindowAttributesInternal(false);
            }
        }
    }

    int CocoaWindow::getRefreshRate() const {
        if (pthread_main_np() != 0) {
            int rate = queryIOSRefreshRate(windowHandle);
            const_cast<CocoaWindow*>(this)->cachedRefreshRate.store(rate, std::memory_order_relaxed);
            return rate;
        } else {
            int rate = cachedRefreshRate.load(std::memory_order_relaxed);
            const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            uint64_t prevNs = g_lastRateRefreshNs.load(std::memory_order_relaxed);
            if (nowNs - prevNs >= 1000000000ULL &&
                g_lastRateRefreshNs.compare_exchange_weak(prevNs, nowNs, std::memory_order_relaxed)) {
                const_cast<CocoaWindow*>(this)->updateRefreshRateInternal(false);
            }
            return rate;
        }
    }

    void CocoaWindow::toggleFullscreen() {}
}

extern "C" __attribute__((visibility("default"), used)) const void* naruto_ios_ensure_metal_layer(const void* handle) {
    if (!handle) {
        fprintf(stderr, "[ios_metal] WARNING: naruto_ios_ensure_metal_layer called with NULL handle!\n");
        return nullptr;
    }
    if ([NSThread isMainThread]) {
        return plume::ensureMetalLayerOnMain(handle);
    }
    __block const void* result = nullptr;
    dispatch_sync(dispatch_get_main_queue(), ^{
        result = plume::ensureMetalLayerOnMain(handle);
    });
    return result;
}

// ============================================================================
// iOS Background/Foreground GPU Lifecycle Gate
// ============================================================================
namespace {
pthread_mutex_t g_iosGpuMtx = PTHREAD_MUTEX_INITIALIZER;
pthread_cond_t g_iosGpuResumeCond = PTHREAD_COND_INITIALIZER;
pthread_cond_t g_iosGpuIdleCond = PTHREAD_COND_INITIALIZER;
std::atomic<bool> g_iosGpuPaused{false};
std::atomic<bool> g_iosGpuWaiterActive{false};
std::atomic<int> g_iosGpuActiveOps{0};
std::atomic<uint64_t> g_iosGpuPauseEpoch{0};
std::atomic<bool> g_iosLifecycleInstalled{false};
std::atomic<int> g_iosThermalState{0};
bool g_iosGpuDrained = false;
void (*g_iosGpuWaitIdleFn)(void*) = nullptr;
void* g_iosGpuWaitIdleCtx = nullptr;
thread_local int g_iosGpuEnterDepth = 0;

static void narutoIOSResumeAudioSequenced(void) {
    if (g_iosGpuPaused.load(std::memory_order_acquire)) {
        return;
    }
    Class avCls = NSClassFromString(@"AVAudioSession");
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    if (avCls && [avCls respondsToSelector:sharedSel]) {
        id session = ((id (*)(id, SEL))objc_msgSend)(avCls, sharedSel);
        if (session) {
            const char* catEnv = std::getenv("SDL_AUDIO_CATEGORY");
            NSString* catName = (catEnv && std::strcmp(catEnv, "playback") == 0)
                ? @"AVAudioSessionCategoryPlayback"
                : @"AVAudioSessionCategorySoloAmbient";
            NSError* err = nil;
            SEL setCatSel = NSSelectorFromString(@"setCategory:error:");
            if ([session respondsToSelector:setCatSel]) {
                ((BOOL (*)(id, SEL, NSString*, NSError**))objc_msgSend)(
                    session, setCatSel, catName, &err);
            }
            err = nil;
            SEL setRateSel = NSSelectorFromString(@"setPreferredSampleRate:error:");
            if ([session respondsToSelector:setRateSel]) {
                ((BOOL (*)(id, SEL, double, NSError**))objc_msgSend)(session, setRateSel, 48000.0, &err);
            }
            err = nil;
            SEL setDurSel = NSSelectorFromString(@"setPreferredIOBufferDuration:error:");
            if ([session respondsToSelector:setDurSel]) {
                ((BOOL (*)(id, SEL, double, NSError**))objc_msgSend)(session, setDurSel, 1024.0 / 48000.0, &err);
            }
            err = nil;
            SEL setActiveSel = NSSelectorFromString(@"setActive:error:");
            if ([session respondsToSelector:setActiveSel]) {
                ((BOOL (*)(id, SEL, BOOL, NSError**))objc_msgSend)(session, setActiveSel, YES, &err);
            }
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g_iosGpuPaused.load(std::memory_order_acquire)) {
            return;
        }
        using SdlAudioPauseFn = void (*)(bool);
        static SdlAudioPauseFn sdlPauseFn = nullptr;
        if (!sdlPauseFn) {
            sdlPauseFn = reinterpret_cast<SdlAudioPauseFn>(dlsym(RTLD_DEFAULT, "naruto_ios_pause_sdl_audio"));
        }
        if (sdlPauseFn) {
            sdlPauseFn(false);
        }
    });
}

static void narutoIOSControlAudioForBackground(bool pause) {
    if (!pause) {
        narutoIOSResumeAudioSequenced();
        return;
    }
    using SdlAudioPauseFn = void (*)(bool);
    static SdlAudioPauseFn sdlPauseFn = nullptr;
    if (!sdlPauseFn) {
        sdlPauseFn = reinterpret_cast<SdlAudioPauseFn>(dlsym(RTLD_DEFAULT, "naruto_ios_pause_sdl_audio"));
    }
    if (sdlPauseFn) {
        sdlPauseFn(true);
    }
}

#if defined(NARUTO_IOS_PGO_GENERATE)
extern "C" int __llvm_profile_write_file(void);
#endif
static void narutoIOSFlushPgoProfile(const char* reason) {
#if defined(NARUTO_IOS_PGO_GENERATE)
    int rc = __llvm_profile_write_file();
    fprintf(stderr, "[ios_pgo] Flushed LLVM PGO profile (%s, rc=%d)\n", reason, rc);
#else
    (void)reason;
#endif
}

static void narutoIOSPauseGpu(const char* reason, bool drainDevice, bool pauseAudio) {
    narutoIOSFlushPgoProfile(reason);
    if (pauseAudio) {
        narutoIOSControlAudioForBackground(true);
    }
    pthread_mutex_lock(&g_iosGpuMtx);
    const bool wasPaused = g_iosGpuPaused.exchange(true, std::memory_order_seq_cst);
    g_iosGpuPauseEpoch.fetch_add(1, std::memory_order_seq_cst);
    g_iosGpuWaiterActive.store(true, std::memory_order_seq_cst);

    if (g_iosGpuActiveOps.load(std::memory_order_seq_cst) > 0) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 400000000L;
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        while (g_iosGpuActiveOps.load(std::memory_order_seq_cst) > 0) {
            if (pthread_cond_timedwait(&g_iosGpuIdleCond, &g_iosGpuMtx, &ts) != 0) {
                break;
            }
        }
    }
    g_iosGpuWaiterActive.store(false, std::memory_order_release);

    const int remainingOps = g_iosGpuActiveOps.load(std::memory_order_acquire);
    void (*idleFn)(void*) = g_iosGpuWaitIdleFn;
    void* idleCtx = g_iosGpuWaitIdleCtx;
    const bool shouldDrain = drainDevice && !g_iosGpuDrained && remainingOps == 0 && idleFn != nullptr;
    if (shouldDrain) {
        idleFn(idleCtx);
        g_iosGpuDrained = true;
    }
    pthread_mutex_unlock(&g_iosGpuMtx);

    if (!wasPaused || shouldDrain) {
        fprintf(stderr, "[ios_lifecycle] GPU PAUSED (%s, drain=%d, active_ops=%d)\n",
                reason, shouldDrain ? 1 : 0, remainingOps);
    }
}

static void narutoIOSResumeGpu(const char* reason) {
    pthread_mutex_lock(&g_iosGpuMtx);
    const bool wasPaused = g_iosGpuPaused.exchange(false, std::memory_order_seq_cst);
    g_iosGpuDrained = false;
    g_iosGpuPauseEpoch.fetch_add(1, std::memory_order_seq_cst);
    pthread_cond_broadcast(&g_iosGpuResumeCond);
    pthread_mutex_unlock(&g_iosGpuMtx);

    narutoIOSControlAudioForBackground(false);
    if (wasPaused) {
        fprintf(stderr, "[ios_lifecycle] GPU RESUMED (%s)\n", reason);
    }
}

static void narutoIOSEnsureLifecycleObservers(void) {
    if (g_iosLifecycleInstalled.load(std::memory_order_acquire)) return;
    pthread_mutex_lock(&g_iosGpuMtx);
    if (g_iosLifecycleInstalled.load(std::memory_order_relaxed)) {
        pthread_mutex_unlock(&g_iosGpuMtx);
        return;
    }
    g_iosLifecycleInstalled.store(true, std::memory_order_release);
    pthread_mutex_unlock(&g_iosGpuMtx);

    NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationWillResignActiveNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        (void)note;
        narutoIOSPauseGpu("WillResignActive", false, false);
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        (void)note;
        narutoIOSPauseGpu("DidEnterBackground", true, true);
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        (void)note;
        narutoIOSResumeGpu("DidBecomeActive");
    }];
    if (@available(iOS 13.0, *)) {
        [nc addObserverForName:UISceneWillDeactivateNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* note) {
            (void)note;
            narutoIOSPauseGpu("SceneWillDeactivate", true, false);
        }];
        [nc addObserverForName:UISceneDidEnterBackgroundNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* note) {
            (void)note;
            narutoIOSPauseGpu("SceneDidEnterBackground", true, true);
        }];
        [nc addObserverForName:UISceneDidActivateNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* note) {
            (void)note;
            narutoIOSResumeGpu("SceneDidActivate");
        }];
    }
    g_iosThermalState.store(static_cast<int>([NSProcessInfo processInfo].thermalState), std::memory_order_relaxed);
    [nc addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        (void)note;
        int st = static_cast<int>([NSProcessInfo processInfo].thermalState);
        g_iosThermalState.store(st, std::memory_order_relaxed);
        fprintf(stderr, "[ios_thermal] thermalState -> %d\n", st);
    }];
    [nc addObserverForName:@"AVAudioSessionInterruptionNotification"
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        NSNumber* typeNum = note.userInfo[@"AVAudioSessionInterruptionTypeKey"];
        if (!typeNum) return;
        NSInteger itype = [typeNum integerValue];
        if (itype == 1) {
            narutoIOSControlAudioForBackground(true);
        } else if (itype == 0 && !g_iosGpuPaused.load(std::memory_order_acquire)) {
            narutoIOSResumeAudioSequenced();
        }
    }];
    fprintf(stderr, "[ios_lifecycle] Installed SYNCHRONOUS (queue:nil) UIKit GPU, Audio & Thermal observers\n");
}
}  // namespace

extern "C" void naruto_ios_gpu_register_idle_fn(void (*fn)(void*), void* ctx) {
    narutoIOSEnsureLifecycleObservers();
    pthread_mutex_lock(&g_iosGpuMtx);
    g_iosGpuWaitIdleFn = fn;
    g_iosGpuWaitIdleCtx = ctx;
    pthread_mutex_unlock(&g_iosGpuMtx);
}

extern "C" void naruto_ios_gpu_enter(void) {
    if (g_iosGpuEnterDepth++ > 0) return;
    if (__builtin_expect(!g_iosLifecycleInstalled.load(std::memory_order_acquire), 0)) {
        narutoIOSEnsureLifecycleObservers();
    }
    // Race-free lockless Dekker fast-path on ARM64: publish active op BEFORE checking pause state.
    g_iosGpuActiveOps.fetch_add(1, std::memory_order_seq_cst);
    if (__builtin_expect(!g_iosGpuPaused.load(std::memory_order_seq_cst), 1)) {
        return;
    }

    if (pthread_main_np() != 0) {
        return;
    }
    if (g_iosGpuActiveOps.fetch_sub(1, std::memory_order_seq_cst) <= 1 &&
        g_iosGpuWaiterActive.load(std::memory_order_seq_cst)) {
        pthread_mutex_lock(&g_iosGpuMtx);
        pthread_cond_broadcast(&g_iosGpuIdleCond);
        pthread_mutex_unlock(&g_iosGpuMtx);
    }

    pthread_mutex_lock(&g_iosGpuMtx);
    while (g_iosGpuPaused.load(std::memory_order_acquire)) {
        pthread_cond_wait(&g_iosGpuResumeCond, &g_iosGpuMtx);
    }
    g_iosGpuActiveOps.fetch_add(1, std::memory_order_seq_cst);
    pthread_mutex_unlock(&g_iosGpuMtx);
}

extern "C" void naruto_ios_gpu_leave(void) {
    if (--g_iosGpuEnterDepth > 0) return;
    if (g_iosGpuEnterDepth < 0) {
        g_iosGpuEnterDepth = 0;
        return;
    }
    // Decrement BEFORE inspecting waiter flag so pause waiter can never miss the final wakeup.
    const int prev = g_iosGpuActiveOps.fetch_sub(1, std::memory_order_seq_cst);
    if (__builtin_expect(prev <= 1 && g_iosGpuWaiterActive.load(std::memory_order_seq_cst), 0)) {
        pthread_mutex_lock(&g_iosGpuMtx);
        pthread_cond_broadcast(&g_iosGpuIdleCond);
        pthread_mutex_unlock(&g_iosGpuMtx);
    }
}

extern "C" void naruto_ios_gpu_wait_if_paused(void) {
    if (!g_iosLifecycleInstalled.load(std::memory_order_acquire)) {
        narutoIOSEnsureLifecycleObservers();
    }
    if (__builtin_expect(!g_iosGpuPaused.load(std::memory_order_acquire), 1)) {
        return;
    }
    if (pthread_main_np() != 0) {
        return;
    }
    pthread_mutex_lock(&g_iosGpuMtx);
    while (g_iosGpuPaused.load(std::memory_order_acquire)) {
        pthread_cond_wait(&g_iosGpuResumeCond, &g_iosGpuMtx);
    }
    pthread_mutex_unlock(&g_iosGpuMtx);
}

extern "C" bool naruto_ios_gpu_is_paused(void) {
    return g_iosGpuPaused.load(std::memory_order_acquire);
}

extern "C" uint64_t naruto_ios_gpu_pause_epoch(void) {
    return g_iosGpuPauseEpoch.load(std::memory_order_acquire);
}

extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_thermal_state(void) {
    return g_iosThermalState.load(std::memory_order_relaxed);
}

namespace {
std::atomic<bool> g_iosFpsHudEnabled{true};
std::atomic<uint32_t> g_iosVkPresentFrames{0};
std::atomic<uint64_t> g_iosVkLastPresentNs{0};
std::atomic<uint32_t> g_iosVkMaxFrameUs{0};
}  // namespace

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_fps_hud_enabled(bool enabled) {
    g_iosFpsHudEnabled.store(enabled, std::memory_order_relaxed);
    if (!enabled) {
        g_iosVkLastPresentNs.store(0, std::memory_order_relaxed);
    }
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_note_frame_present_ns(uint64_t nowNs) {
    if (__builtin_expect(!g_iosFpsHudEnabled.load(std::memory_order_relaxed), 0)) {
        return;
    }
    g_iosVkPresentFrames.fetch_add(1, std::memory_order_relaxed);
    if (nowNs == 0) nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const uint64_t prevNs = g_iosVkLastPresentNs.exchange(nowNs, std::memory_order_relaxed);
    if (prevNs != 0 && nowNs > prevNs) {
        const uint64_t deltaUs = (nowNs - prevNs) / 1000ULL;
        if (deltaUs < 500000ULL) {
            uint32_t cur = g_iosVkMaxFrameUs.load(std::memory_order_relaxed);
            const uint32_t d = static_cast<uint32_t>(deltaUs);
            while (d > cur && !g_iosVkMaxFrameUs.compare_exchange_weak(cur, d, std::memory_order_relaxed)) {
            }
        }
    }
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_note_frame_present(void) {
    naruto_ios_note_frame_present_ns(0);
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_consume_vk_frame_stats(
    uint32_t* outFrames, uint32_t* outMaxUs) {
    const uint32_t f = g_iosVkPresentFrames.exchange(0, std::memory_order_relaxed);
    const uint32_t m = g_iosVkMaxFrameUs.exchange(0, std::memory_order_relaxed);
    if (outFrames) *outFrames = f;
    if (outMaxUs) *outMaxUs = m;
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_get_target_metal_scale(
    float* outEffectiveScale, float* outNativeScale) {
    if (pthread_main_np() != 0) {
        CGRect b = [[UIScreen mainScreen] bounds];
        CGFloat n = [[UIScreen mainScreen] nativeScale];
        narutoUpdateScaleCacheOnMain(b, n);
    }
    if (outEffectiveScale) *outEffectiveScale = g_cachedEffScale.load(std::memory_order_acquire);
    if (outNativeScale) *outNativeScale = g_cachedNativeScale.load(std::memory_order_acquire);
}

extern "C" __attribute__((visibility("default"), used)) void naruto_ios_get_target_swapchain_info(
    uint32_t* outWidth, uint32_t* outHeight, float* outEffectiveScale, float* outNativeScale) {
    uint32_t tw = g_cachedTargetW.load(std::memory_order_acquire);
    uint32_t th = g_cachedTargetH.load(std::memory_order_acquire);
    if (pthread_main_np() != 0 || tw == 0 || th == 0) {
        CGRect bounds = [[UIScreen mainScreen] bounds];
        CGFloat native = [[UIScreen mainScreen] nativeScale];
        narutoUpdateScaleCacheOnMain(bounds, native);
        tw = g_cachedTargetW.load(std::memory_order_acquire);
        th = g_cachedTargetH.load(std::memory_order_acquire);
    }
    if (outWidth) *outWidth = tw;
    if (outHeight) *outHeight = th;
    if (outEffectiveScale) *outEffectiveScale = g_cachedEffScale.load(std::memory_order_acquire);
    if (outNativeScale) *outNativeScale = g_cachedNativeScale.load(std::memory_order_acquire);
}

// Keeps SDL_GetWindowSizeInPixels 100% aligned with CAMetalLayer.drawableSize so
// present.cpp / Plume never sees a mismatch (e.g. 2622x1206 vs 1748x804) that triggers
// per-frame VkSwapchainKHR recreation!
extern "C" __attribute__((visibility("default"), used)) void naruto_ios_clamp_sdl_pixel_size(
    int* ioW, int* ioH) {
    if (!ioW || !ioH || *ioW <= 0 || *ioH <= 0) return;
    uint32_t tw = 0, th = 0;
    float eff = 2.0f, native = 3.0f;
    naruto_ios_get_target_swapchain_info(&tw, &th, &eff, &native);
    if (tw < 320u || th < 240u || eff >= native - 0.05f) return;
    const bool isLandscape = (*ioW >= *ioH);
    const int maxW = static_cast<int>(isLandscape ? tw : th);
    const int maxH = static_cast<int>(isLandscape ? th : tw);
    if (*ioW > maxW + 16 || *ioH > maxH + 16) {
        *ioW = maxW;
        *ioH = maxH;
    }
}
'''


def make_marker(tag: str, is_cmake: bool = False) -> str:
    clean = re.sub(r'[^A-Za-z0-9_]+', '_', tag).strip('_')
    return f'# NARUTO_IOS_A19_{clean}' if is_cmake else f'/* NARUTO_IOS_A19_{clean} */'


def patch_file(path: Path, transform, tag: str = 'PATCHED', is_cmake: bool = False, quiet_miss: bool = False):
    if not path.is_file():
        print(f'[PATCH][SKIP] Missing: {path}', flush=True)
        return False
    marker = make_marker(tag, is_cmake=is_cmake)
    text = path.read_text(errors='replace')
    if marker in text:
        return True
    updated = transform(text)
    if updated != text:
        path.write_text(f'{marker}\n{updated}')
        print(f'[PATCH][OK] {path.name} ({tag})', flush=True)
        return True
    if not quiet_miss:
        print(f'[PATCH][WARN] Pattern not matched in {path} ({tag})', flush=True)
    return False


def iter_source_files(root: Path):
    exts = {'.c', '.cc', '.cpp', '.cxx', '.h', '.hh', '.hpp', '.m', '.mm'}
    if not root.is_dir():
        return
    for p in root.rglob('*'):
        if not p.is_file() or p.suffix.lower() not in exts:
            continue
        if any(part in ('generated', 'thirdparty', 'third_party', '.git') for part in p.parts):
            continue
        yield p


def _count_cmake_parens(line: str) -> int:
    in_quote = False
    escaped = False
    delta = 0
    for ch in line:
        if escaped:
            escaped = False
            continue
        if ch == '\\' and in_quote:
            escaped = True
            continue
        if ch == '"':
            in_quote = not in_quote
            continue
        if ch == '#' and not in_quote:
            break
        if not in_quote:
            if ch == '(':
                delta += 1
            elif ch == ')':
                delta -= 1
    return delta


def _transform_cmake_blocks(text: str, cmd_names: tuple[str, ...], handler) -> str:
    cmd_re = re.compile(r'(?i)^\s*(?:' + '|'.join(re.escape(c) for c in cmd_names) + r')\s*\(')
    lines = text.splitlines(keepends=True)
    out = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if cmd_re.match(line):
            depth = 0
            buf = []
            j = i
            while j < len(lines):
                cur = lines[j]
                buf.append(cur)
                depth += _count_cmake_parens(cur)
                j += 1
                if depth <= 0:
                    break
            block = ''.join(buf)
            out.append(handler(block))
            i = j
            continue
        out.append(line)
        i += 1
    return ''.join(out)


def _replace_code_lines(text: str, regex: re.Pattern, repl_fn) -> tuple[str, bool]:
    changed = False
    in_block_comment = False
    out_lines = []
    for line in text.splitlines(keepends=True):
        stripped = line.lstrip()
        if in_block_comment:
            out_lines.append(line)
            if '*/' in line:
                in_block_comment = False
            continue
        if stripped.startswith('/*'):
            out_lines.append(line)
            if '*/' not in line[line.find('/*') + 2:]:
                in_block_comment = True
            continue
        if stripped.startswith(('//', '*', '#')):
            out_lines.append(line)
            continue
        code, sep, comment = line.partition('//')
        if regex.search(code):
            new_code = regex.sub(repl_fn, code)
            if new_code != code:
                changed = True
                code = new_code
        out_lines.append(code + sep + comment)
    return ''.join(out_lines), changed


def patch_all_mach_vm(pc: Path, sdk: Path):
    inc_re = re.compile(r'^[ \t]*#\s*include\s*[<"]mach/mach_vm\.h[>"]', re.MULTILINE)
    for base in (sdk / 'src', pc / 'app/src'):
        for p in iter_source_files(base):
            txt = p.read_text(errors='replace')
            if inc_re.search(txt):
                patch_file(p, lambda t: inc_re.sub(lambda _: MACH_VM_IOS_SHIM, t), tag='MACH_VM_SHIM')


def patch_sdl_uikit_window(pc: Path, sdk: Path):
    prop_re = re.compile(r'\bSDL_PROP_WINDOW_COCOA_WINDOW_POINTER\b')
    prop_header = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#endif\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '#define NARUTO_IOS_SDL_WINDOW_PROP SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER\n'
        '#else\n'
        '#define NARUTO_IOS_SDL_WINDOW_PROP SDL_PROP_WINDOW_COCOA_WINDOW_POINTER\n'
        '#endif\n'
    )
    for base in (sdk / 'src', pc / 'app/src'):
        for p in iter_source_files(base):
            txt = p.read_text(errors='replace')
            if 'SDL_PROP_WINDOW_COCOA_WINDOW_POINTER' not in txt:
                continue

            def transform(t: str) -> str:
                updated, changed = _replace_code_lines(t, prop_re, lambda _: 'NARUTO_IOS_SDL_WINDOW_PROP')
                return (prop_header + updated) if changed else t

            patch_file(p, transform, tag='SDL_UIKIT_PROP_V2', quiet_miss=True)


def patch_sdl_pixel_size_sync(pc: Path, sdk: Path):
    """Aligns SDL_GetWindowSizeInPixels with effective CAMetalLayer.drawableSize so Plume/present never loops vkCreateSwapchainKHR."""
    call_re = re.compile(r'(?<![\w.>:])SDL_GetWindowSizeInPixels\s*\(')
    shim = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#if TARGET_OS_IPHONE\n'
        '#include <SDL3/SDL_video.h>\n'
        '#include <dlfcn.h>\n'
        'static inline bool naruto_ios_sdl_get_window_size_in_pixels(SDL_Window* window, int* w, int* h) {\n'
        '  bool ok = SDL_GetWindowSizeInPixels(window, w, h);\n'
        '  if (ok && w && h) {\n'
        '    using ClampFn = void (*)(int*, int*);\n'
        '    static ClampFn fn = nullptr;\n'
        '    if (!fn) fn = reinterpret_cast<ClampFn>(dlsym(RTLD_DEFAULT, "naruto_ios_clamp_sdl_pixel_size"));\n'
        '    if (fn) fn(w, h);\n'
        '  }\n'
        '  return ok;\n'
        '}\n'
        '#else\n'
        '#define naruto_ios_sdl_get_window_size_in_pixels SDL_GetWindowSizeInPixels\n'
        '#endif\n'
        '#else\n'
        '#define naruto_ios_sdl_get_window_size_in_pixels SDL_GetWindowSizeInPixels\n'
        '#endif\n'
    )
    for base in (sdk / 'src', pc / 'app/src'):
        for p in iter_source_files(base):
            if p.suffix.lower() not in ('.cpp', '.cc', '.cxx', '.mm'):
                continue
            if p.name in ('ios_vpad.mm', 'ios_perf_hud.mm', 'plume_apple.mm'):
                continue
            raw = p.read_text(errors='replace')
            if not call_re.search(raw):
                continue

            def transform(t: str) -> str:
                updated, ch = _replace_code_lines(t, call_re, lambda _: 'naruto_ios_sdl_get_window_size_in_pixels(')
                return (shim + updated) if ch else t

            patch_file(p, transform, tag='SDL_PIXEL_SIZE_SYNC_V1', quiet_miss=True)


def patch_ios_metal_surface(pc: Path, sdk: Path, plume: Path):
    decl = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#if TARGET_OS_IPHONE\n'
        'extern "C" const void* naruto_ios_ensure_metal_layer(const void* handle);\n'
        'static inline const void* naruto_ios_to_raw_ptr(const void* p) { return p; }\n'
        'static inline const void* naruto_ios_to_raw_ptr(decltype(nullptr)) { return nullptr; }\n'
        '#ifdef __OBJC__\n'
        '@class CAMetalLayer;\n'
        '#if __has_feature(objc_arc)\n'
        'static inline const void* naruto_ios_to_raw_ptr(id obj) {\n'
        '  return (__bridge const void*)obj;\n'
        '}\n'
        '#endif\n'
        '#endif\n'
        '#if defined(__OBJC__) && __has_feature(objc_arc)\n'
        '#define NARUTO_IOS_WRAP_METAL_LAYER(x) ((__bridge const CAMetalLayer*)naruto_ios_ensure_metal_layer(naruto_ios_to_raw_ptr(x)))\n'
        '#else\n'
        '#define NARUTO_IOS_WRAP_METAL_LAYER(x) ((const CAMetalLayer*)naruto_ios_ensure_metal_layer(naruto_ios_to_raw_ptr(x)))\n'
        '#endif\n'
        '#else\n'
        '#define NARUTO_IOS_WRAP_METAL_LAYER(x) (x)\n'
        '#endif\n'
        '#endif\n'
    )
    player_re = re.compile(r'((?:\.|->)\s*pLayer\s*=\s*)([^;,\n}]+)([;,\n}])')

    for label, base, do_patch in (
        ('plume', plume, True),
        ('app/src', pc / 'app/src', True),
        ('sdk/src', sdk / 'src', False),
    ):
        for p in iter_source_files(base):
            txt = p.read_text(errors='replace')
            if (
                'vkCreateMetalSurfaceEXT' not in txt
                and 'VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT' not in txt
                and 'pLayer' not in txt
            ):
                continue
            print(f'[PATCH][AUDIT] Metal surface site in {label}: {p.relative_to(base)}', flush=True)
            if not do_patch or p.suffix.lower() not in ('.cpp', '.cc', '.cxx', '.mm'):
                continue

            def transform(t: str) -> str:
                updated, changed = _replace_code_lines(
                    t,
                    player_re,
                    lambda m: f'{m.group(1)}NARUTO_IOS_WRAP_METAL_LAYER({m.group(2).strip()}){m.group(3)}',
                )
                return (decl + updated) if changed else t

            patch_file(p, transform, tag='IOS_METAL_SURFACE_LAYER_V1', quiet_miss=True)


def patch_ios_prohibited_posix(pc: Path):
    fork_re = re.compile(r'(?<![\w.>:])(?:::)?\bfork\s*\(\s*\)')
    sys_re = re.compile(r'(?<![\w.>:])(?:(?:std::|::)system\s*\(|\bsystem\s*\(\s*")')
    popen_re = re.compile(r'(?<!FILE\*\s)(?<!FILE\s\*\s)(?<![\w.>:])(?:::)?\bpopen\s*\(')

    fork_helper = (
        '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n'
        '#include <unistd.h>\n'
        'static inline pid_t naruto_ios_fork(void) {\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n  return -1;\n#else\n  return fork();\n#endif\n}\n'
    )
    sys_helper = (
        '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n'
        '#include <stdlib.h>\n'
        'static inline int naruto_ios_system(const char* cmd) {\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n  (void)cmd; return -1;\n#else\n  return system(cmd);\n#endif\n}\n'
    )
    popen_helper = (
        '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n'
        '#include <stdio.h>\n'
        'static inline FILE* naruto_ios_popen(const char* cmd, const char* mode) {\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n  (void)cmd; (void)mode; return NULL;\n#else\n  return popen(cmd, mode);\n#endif\n}\n'
    )

    for target in iter_source_files(pc / 'app/src'):
        raw = target.read_text(errors='replace')
        has_fork = bool(fork_re.search(raw))
        has_sys = bool(sys_re.search(raw))
        has_popen = bool(popen_re.search(raw))
        if not (has_fork or has_sys or has_popen):
            continue

        def transform(text: str) -> str:
            headers = []
            updated = text
            any_changed = False
            if has_fork:
                updated, ch = _replace_code_lines(updated, fork_re, lambda _: 'naruto_ios_fork()')
                if ch:
                    headers.append(fork_helper)
                    any_changed = True
            if has_sys:
                updated, ch = _replace_code_lines(
                    updated, sys_re,
                    lambda m: 'naruto_ios_system("' if m.group(0).endswith('"') else 'naruto_ios_system('
                )
                if ch:
                    headers.append(sys_helper)
                    any_changed = True
            if has_popen:
                updated, ch = _replace_code_lines(updated, popen_re, lambda _: 'naruto_ios_popen(')
                if ch:
                    headers.append(popen_helper)
                    any_changed = True
            return (''.join(headers) + updated) if any_changed else text

        patch_file(target, transform, tag='IOS_PROHIBITED_POSIX_V2', quiet_miss=True)


def patch_platform_posix(pc: Path):
    target = pc / 'app/src/gpu/common/platform_posix.cpp'

    def transform(text: str) -> str:
        text = re.sub(r'^/\* NARUTO_IOS_A19_PLATFORM_POSIX_V\d+ \*/\n', '', text)
        changed = False
        old_qos = 'pthread_set_qos_class_self_np(priority == ThreadPriority::kLowest ? QOS_CLASS_UTILITY : QOS_CLASS_DEFAULT, 0);'
        if old_qos in text:
            text = text.replace(
                old_qos,
                '\n#if TARGET_OS_IPHONE\n'
                '  pthread_set_qos_class_self_np(\n'
                '      priority == ThreadPriority::kLowest ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INTERACTIVE, 0);\n'
                '#else\n'
                '  pthread_set_qos_class_self_np(\n'
                '      priority == ThreadPriority::kLowest ? QOS_CLASS_UTILITY : QOS_CLASS_DEFAULT, 0);\n'
                '#endif'
            )
            changed = True

        old_loader = 'void PrepareVulkanLoader() {\n  static std::once_flag once;\n  std::call_once(once, [] {'
        if old_loader in text:
            text = text.replace(
                old_loader,
                'void PrepareVulkanLoader() {\n'
                '  static std::once_flag once;\n'
                '  std::call_once(once, [] {\n'
                '#if TARGET_OS_IPHONE\n'
                '    char exe_path[1024];\n'
                '    uint32_t exe_size = sizeof(exe_path);\n'
                '    if (_NSGetExecutablePath(exe_path, &exe_size) == 0) {\n'
                '      if (char* slash = std::strrchr(exe_path, \'/\')) {\n'
                '        *slash = 0;\n'
                '        char buf[1280];\n'
                '        std::snprintf(buf, sizeof(buf), "%s/Frameworks/MoltenVK.framework/MoltenVK", exe_path);\n'
                '        if (dlopen(buf, RTLD_NOW | RTLD_GLOBAL)) return;\n'
                '        std::snprintf(buf, sizeof(buf), "%s/libMoltenVK.dylib", exe_path);\n'
                '        if (dlopen(buf, RTLD_NOW | RTLD_GLOBAL)) return;\n'
                '      }\n'
                '    }\n'
                '    const char* ios_candidates[] = {\n'
                '        "@executable_path/Frameworks/MoltenVK.framework/MoltenVK",\n'
                '        "MoltenVK.framework/MoltenVK",\n'
                '        "@executable_path/Frameworks/libMoltenVK.dylib",\n'
                '        "libMoltenVK.dylib",\n'
                '    };\n'
                '    for (const char* path : ios_candidates) {\n'
                '      if (dlopen(path, RTLD_NOW | RTLD_GLOBAL)) break;\n'
                '    }\n'
                '    return;\n'
                '#endif'
            )
            changed = True

        old_metal_view = (
            '    window.kind = NativeWindow::Kind::kMetal;\n'
            '    window.window = SDL_Metal_GetLayer(view);'
        )
        if old_metal_view in text:
            text = text.replace(
                old_metal_view,
                '    window.kind = NativeWindow::Kind::kMetal;\n'
                '    window.window = SDL_Metal_GetLayer(view);\n'
                '#if TARGET_OS_IPHONE\n'
                '    static void* last_logged_layer = nullptr;\n'
                '    if (window.window != last_logged_layer) {\n'
                '      last_logged_layer = window.window;\n'
                '      using EnsureLayerFn = const void* (*)(const void*);\n'
                '      if (auto fn = reinterpret_cast<EnsureLayerFn>(dlsym(RTLD_DEFAULT, "naruto_ios_ensure_metal_layer"))) {\n'
                '        fn(window.window);\n'
                '      }\n'
                '      int pw = 0, ph = 0;\n'
                '      SDL_GetWindowSizeInPixels(sdl, &pw, &ph);\n'
                '      std::fprintf(stderr, "[ios_metal_view] SDL_MetalView=%p CAMetalLayer=%p px=%dx%d\\n", view, window.window, pw, ph);\n'
                '    }\n'
                '#endif',
                1,
            )
            changed = True

        if changed:
            prefix = (
                '#if defined(__APPLE__)\n'
                '#include <TargetConditionals.h>\n'
                '#include <mach-o/dyld.h>\n'
                '#include <dlfcn.h>\n'
                '#include <cstdio>\n'
                '#include <cstdlib>\n'
                '#include <cstring>\n'
                '#endif\n'
            )
            text = prefix + text
        return text

    patch_file(target, transform, tag='PLATFORM_POSIX_V8')


def patch_app_entry(pc: Path):
    app_entry = pc / 'app/src/app_entry.cpp'

    def transform_bypass(text: str) -> str:
        needle = 'int RunWindowedApp(int argc, char** argv) {\n'
        if needle not in text:
            return text
        header = '' if 'TargetConditionals.h' in text else '#include <TargetConditionals.h>\n'
        return header + text.replace(
            needle,
            needle +
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  return RunChildWindowedApp(argc, argv);\n'
            '#endif\n'
        )

    patch_file(app_entry, transform_bypass, tag='APP_ENTRY_BYPASS')

    main_re = re.compile(r'(?:^\s*int\s+main\s*\(|\bREX_DEFINE_APP\b)', re.MULTILINE)
    main_file = None
    candidates = [app_entry] + [
        p for p in iter_source_files(pc / 'app/src')
        if p != app_entry and p.suffix in ('.cpp', '.mm', '.c')
    ]
    for p in candidates:
        if p.is_file() and main_re.search(p.read_text(errors='replace')):
            main_file = p
            break

    if main_file:
        print(f'[PATCH][INFO] Found entry point in {main_file.relative_to(pc)}', flush=True)

        def inject_sdl_main(text: str) -> str:
            if 'SDL_main.h' in text:
                return text
            snippet = (
                '#if defined(__APPLE__)\n'
                '#include <TargetConditionals.h>\n'
                '#if TARGET_OS_IPHONE\n'
                '#include <SDL3/SDL_main.h>\n'
                '#endif\n'
                '#endif\n'
            )
            return snippet + text

        patch_file(main_file, inject_sdl_main, tag='SDL_MAIN_IOS')
    else:
        print('[PATCH][WARN] Entry point (main / REX_DEFINE_APP) not found in app/src', flush=True)


def _generate_ios_stubs_from_mm(text: str) -> str:
    safe_includes = []
    for line in text.splitlines():
        s = line.strip()
        if re.match(r'^#\s*include\s*"[^"]+"\s*$', s):
            safe_includes.append(s)
        elif re.match(r'^#\s*include\s*<(?:cstd\w+|std\w+|functional|string|vector|memory|atomic|optional|utility|filesystem|type_traits)>', s):
            safe_includes.append(s)

    clean = re.sub(r'/\*[\s\S]*?\*/', '', text)
    clean = re.sub(r'//[^\n]*', '', clean)
    clean = re.sub(r'^[ \t]*#[^\n]*', '', clean, flags=re.MULTILINE)
    clean = re.sub(r'@(?:interface|implementation)\b[\s\S]*?@end\b', '', clean)

    objc_mac_re = re.compile(r'\b(?:NS|CG|CF|IO|MTL|GC)[A-Z]\w*|\b(?:id|SEL|BOOL|NSEvent|NSWindow|NSView)\b')
    out = list(dict.fromkeys(safe_includes))
    if out:
        out.append('')

    ns_stack = []
    i = 0
    n = len(clean)
    buf = []

    def skip_balanced_braces(pos: int) -> int:
        depth = 1
        in_str = None
        esc = False
        while pos < n and depth > 0:
            c = clean[pos]
            if esc:
                esc = False
            elif in_str:
                if c == '\\':
                    esc = True
                elif c == in_str:
                    in_str = None
            else:
                if c in ('"', "'"):
                    in_str = c
                elif c == '{':
                    depth += 1
                elif c == '}':
                    depth -= 1
            pos += 1
        return pos

    while i < n:
        ch = clean[i]
        if ch == ';':
            buf.clear()
            i += 1
            continue
        if ch == '}':
            buf.clear()
            if ns_stack:
                ns_stack.pop()
                out.append('}')
            i += 1
            continue
        if ch == '{':
            header = ' '.join(''.join(buf).split())
            buf.clear()
            i += 1
            if re.match(r'^namespace\s+[A-Za-z_][\w:]*$', header) or re.match(r'^extern\s+"C"$', header):
                ns_stack.append(header)
                out.append(f'{header} {{')
                continue
            if re.match(r'^namespace\s*$', header):
                i = skip_balanced_braces(i)
                continue
            if (
                '(' in header and ')' in header
                and not re.match(r'^(?:static|class|struct|enum|union|template)\b', header)
                and not objc_mac_re.search(header)
            ):
                rparen = header.rfind(')')
                sig_only = header[:rparen + 1]
                after_rparen = header[rparen + 1:].strip()
                ret_part = header.split('(', 1)[0].strip()
                if '~' in ret_part or re.match(r'^[A-Za-z_][\w:]*$', ret_part):
                    out.append(f'{sig_only} {{}}')
                else:
                    trailing = re.search(r'->\s*(.+?)\s*$', after_rparen)
                    if trailing:
                        ret_type = trailing.group(1).strip()
                    else:
                        ret_type = re.sub(r'[A-Za-z_][\w:]*\s*$', '', ret_part).strip()
                        ret_type = re.sub(r'\b(?:inline|constexpr|virtual|explicit)\b', '', ret_type).strip()
                    if ret_type == 'void':
                        out.append(f'{header} {{}}')
                    elif ret_type and not ret_type.endswith('&'):
                        out.append(f'{header} {{ return {{}}; }}')
            i = skip_balanced_braces(i)
            continue
        buf.append(ch)
        i += 1

    while ns_stack:
        ns_stack.pop()
        out.append('}')
    return '\n'.join(out) + '\n'


def patch_home_button_mac(pc: Path):
    target = pc / 'app/src/menu/home_button_mac.mm'

    def transform(text: str) -> str:
        stubs = _generate_ios_stubs_from_mm(text)
        print(f'[PATCH][INFO] Generated iOS stubs for home_button_mac.mm:\n{stubs}', flush=True)
        return (
            '#include <TargetConditionals.h>\n'
            '#if !TARGET_OS_IPHONE\n'
            + text +
            '\n#else\n'
            + stubs +
            '#endif\n'
        )

    patch_file(target, transform, tag='HOME_BUTTON_IOS_V3')


def patch_data_paths(pc: Path):
    target = pc / 'app/src/data_paths.cpp'

    def transform(text: str) -> str:
        old_apple = (
            '#if defined(__APPLE__)\n'
            '    // In a macOS app bundle the executable is in Contents/MacOS; the defaults\n'
            '    // and the data descriptor beside it are in Contents/Resources.\n'
            '    if (paths.install_dir.filename() == "MacOS" &&\n'
            '        paths.install_dir.parent_path().filename() == "Contents")\n'
            '      paths.distribution_dir = paths.resources_dir =\n'
            '          paths.install_dir.parent_path() / "Resources";\n'
            '#endif'
        )
        if old_apple not in text:
            return text
        header_add = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#include <cstdlib>\n'
            '#endif\n'
        )
        new_apple = (
            '#if defined(__APPLE__)\n'
            '#if TARGET_OS_IPHONE\n'
            '    if (const char* home = std::getenv("HOME"); home && home[0]) {\n'
            '      paths.distribution_dir = std::filesystem::path(home) / "Documents";\n'
            '    }\n'
            '#else\n'
            '    if (paths.install_dir.filename() == "MacOS" &&\n'
            '        paths.install_dir.parent_path().filename() == "Contents")\n'
            '      paths.distribution_dir = paths.resources_dir =\n'
            '          paths.install_dir.parent_path() / "Resources";\n'
            '#endif\n'
            '#endif'
        )
        return header_add + text.replace(old_apple, new_apple)

    patch_file(target, transform, tag='DATA_PATHS_IOS')


def patch_plume(pc: Path, plume: Path):
    cmake = pc / 'tools/native-renderer/plume-engine.cmake'

    def handle_clean_msg(block: str) -> str:
        low = block.lower()
        if any(k in low for k in ('must be clean', 'differs from the accepted identity', 'accepted identity')):
            end = '' if block.endswith('\n') else '\n'
            return f'if(NOT IOS)\n{block}{end}endif()\n'
        return block

    def transform_cmake(text: str) -> str:
        if '"-framework UIKit"' not in text:
            cocoa_re = re.compile(
                r'target_link_libraries\(\s*native_renderer_plume_vulkan\s+PUBLIC\s+'
                r'"-framework Cocoa"\s+"-framework QuartzCore"\s+"-framework Metal"\s*\)'
            )
            replacement = (
                'if(IOS)\n'
                '            target_link_libraries(native_renderer_plume_vulkan PUBLIC "-framework UIKit" "-framework Foundation"\n'
                '                                  "-framework QuartzCore" "-framework Metal" "-framework IOSurface")\n'
                '        else()\n'
                '            target_link_libraries(native_renderer_plume_vulkan PUBLIC "-framework Cocoa" "-framework QuartzCore"\n'
                '                                  "-framework Metal")\n'
                '        endif()'
            )
            text = cocoa_re.sub(lambda _: replacement, text)
        text = _transform_cmake_blocks(text, ('message',), handle_clean_msg)
        text = re.sub(
            r'(?m)^([ \t]*)(if\s*\([^\n)]*(?:identity|IDENTITY|patch)[^\n)]*\))',
            r'\1if(FALSE) # patched out for iOS\n\1# \2',
            text,
        )
        return text

    patch_file(cmake, transform_cmake, tag='PLUME_CMAKE_V7', is_cmake=True)

    plume_mm = plume / 'plume_apple.mm'

    def transform_mm(text: str) -> str:
        text = re.sub(r'^/\* NARUTO_IOS_A19_PLUME_UIKIT_V\d+ \*/\n', '', text)
        m = re.match(
            r'^#include <TargetConditionals\.h>\n#if !TARGET_OS_IPHONE\n([\s\S]*)\n#else\n\s*#include "plume_apple\.h"[\s\S]*\n#endif\s*$',
            text,
        )
        orig = m.group(1) if m else text
        return (
            '#include <TargetConditionals.h>\n'
            '#if !TARGET_OS_IPHONE\n'
            + orig +
            '\n#else\n'
            + PLUME_IOS_UIKIT_IMPL +
            '\n#endif\n'
        )

    patch_file(plume_mm, transform_mm, tag='PLUME_UIKIT_V28')


def patch_volk_ios(plume: Path):
    target = plume / 'contrib/volk/volk.c'

    def transform(text: str) -> str:
        text = re.sub(r'^/\* NARUTO_IOS_A19_VOLK_IOS_V\d+ \*/\n', '', text)
        changed = False
        pat = re.compile(
            r'^([ \t]*)(void\s*\*\s*)?module\s*=\s*dlopen\(\s*"libvulkan\.dylib"\s*,\s*RTLD_NOW\s*\|\s*RTLD_LOCAL\s*\)\s*;',
            re.MULTILINE,
        )
        m = pat.search(text)
        if m and 'NARUTO_IOS_VOLK_MVK_DLOPEN' not in text:
            indent, decl = m.group(1), m.group(2) or ''
            replacement = (
                f'{indent}{decl}module = NULL; /* NARUTO_IOS_VOLK_MVK_DLOPEN */\n'
                '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
                f'{indent}{{\n'
                f'{indent}\tchar exe_path[1024];\n'
                f'{indent}\tuint32_t exe_size = (uint32_t)sizeof(exe_path);\n'
                f'{indent}\tif (_NSGetExecutablePath(exe_path, &exe_size) == 0) {{\n'
                f'{indent}\t\tchar* slash = strrchr(exe_path, \'/\');\n'
                f'{indent}\t\tif (slash) {{\n'
                f'{indent}\t\t\tchar mvk_path[1280];\n'
                f'{indent}\t\t\t*slash = 0;\n'
                f'{indent}\t\t\tsnprintf(mvk_path, sizeof(mvk_path), "%s/Frameworks/MoltenVK.framework/MoltenVK", exe_path);\n'
                f'{indent}\t\t\tmodule = dlopen(mvk_path, RTLD_NOW | RTLD_LOCAL);\n'
                f'{indent}\t\t\tif (!module) {{\n'
                f'{indent}\t\t\t\tsnprintf(mvk_path, sizeof(mvk_path), "%s/libMoltenVK.dylib", exe_path);\n'
                f'{indent}\t\t\t\tmodule = dlopen(mvk_path, RTLD_NOW | RTLD_LOCAL);\n'
                f'{indent}\t\t\t}}\n'
                f'{indent}\t\t}}\n'
                f'{indent}\t}}\n'
                f'{indent}\tif (!module)\n'
                f'{indent}\t\tmodule = dlopen("@executable_path/Frameworks/MoltenVK.framework/MoltenVK", RTLD_NOW | RTLD_LOCAL);\n'
                f'{indent}\tif (!module)\n'
                f'{indent}\t\tmodule = dlopen("MoltenVK.framework/MoltenVK", RTLD_NOW | RTLD_LOCAL);\n'
                f'{indent}}}\n'
                '#endif\n'
                f'{indent}if (!module)\n'
                f'{indent}\tmodule = dlopen("libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);'
            )
            text = text[:m.start()] + replacement + text[m.end():]
            changed = True

        custom_re = re.compile(
            r'(void\s+volkInitializeCustom\s*\(\s*PFN_vkGetInstanceProcAddr\s+(\w+)\s*\)\s*\{)',
            re.MULTILINE,
        )
        if 'naruto_ios_install_vk_proxy_raw' not in text:
            mc = custom_re.search(text)
            if mc:
                arg_name = mc.group(2)
                hook = (
                    f'{mc.group(1)}\n'
                    '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
                    f'\tif ({arg_name}) {arg_name} = (PFN_vkGetInstanceProcAddr)naruto_ios_install_vk_proxy_raw((void*){arg_name});\n'
                    '#endif'
                )
                text = text[:mc.start()] + hook + text[mc.end():]
                changed = True
            dlsym_gipa_re = re.compile(r'dlsym\s*\(\s*([^,()]+)\s*,\s*"vkGetInstanceProcAddr"\s*\)')
            if dlsym_gipa_re.search(text):
                text = dlsym_gipa_re.sub(
                    r'naruto_ios_install_vk_proxy_raw(dlsym(\1, "vkGetInstanceProcAddr"))',
                    text,
                )
                changed = True

        if not changed:
            return text

        header = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#if TARGET_OS_IPHONE\n'
            '#include <mach-o/dyld.h>\n'
            '#include <stdint.h>\n'
            '#include <stdio.h>\n'
            '#include <string.h>\n'
            '#ifdef __cplusplus\n'
            'extern "C" void* naruto_ios_install_vk_proxy_raw(void* real_gipa);\n'
            '#else\n'
            'extern void* naruto_ios_install_vk_proxy_raw(void* real_gipa);\n'
            '#endif\n'
            '#else\n'
            '#define naruto_ios_install_vk_proxy_raw(x) (x)\n'
            '#endif\n'
            '#else\n'
            '#define naruto_ios_install_vk_proxy_raw(x) (x)\n'
            '#endif\n'
        )
        return header + text

    patch_file(target, transform, tag='VOLK_IOS_V7')


def patch_shader_cache(pc: Path):
    target = pc / 'tools/native-renderer/shader-cache.cmake'

    def transform(text: str) -> str:
        text = text.replace(
            '  add_executable(${target}_shader_compress "${tools}/shader-compress.cpp")\n'
            '  target_link_libraries(${target}_shader_compress PRIVATE libzstd_static)\n'
            '  target_link_libraries(${target} PRIVATE libzstd_static)',
            '  target_link_libraries(${target} PRIVATE libzstd_static)\n'
            '  if(IOS AND NARUTORISE_HOST_SHADER_COMPRESS)\n'
            '    set(_shader_compress_cmd "${NARUTORISE_HOST_SHADER_COMPRESS}")\n'
            '    set(_shader_compress_dep "${NARUTORISE_HOST_SHADER_COMPRESS}")\n'
            '  else()\n'
            '    add_executable(${target}_shader_compress "${tools}/shader-compress.cpp")\n'
            '    target_link_libraries(${target}_shader_compress PRIVATE libzstd_static)\n'
            '    set(_shader_compress_cmd "$<TARGET_FILE:${target}_shader_compress>")\n'
            '    set(_shader_compress_dep ${target}_shader_compress)\n'
            '  endif()'
        )
        text = text.replace(
            '    add_executable(${target}_smolv_encode "${tools}/smolv-encode.cpp")\n'
            '    target_link_libraries(${target}_smolv_encode PRIVATE ${target}_smolv)\n'
            '    target_link_libraries(${target} PRIVATE ${target}_smolv)\n'
            '    target_compile_definitions(${target} PRIVATE NARUTORISE_SHADER_CACHE_SPIRV=1)\n'
            '    set(spirv --spirv-val "${NARUTORISE_SPIRV_VAL}" --smolv-encode "$<TARGET_FILE:${target}_smolv_encode>"\n'
            '              --passes "${passes}")\n'
            '    set(spirv_outputs "${out}/shader_cache_spirv.bin" "${out}/shader_manifest.json")\n'
            '    set(spirv_encoder ${target}_smolv_encode)  # Reruns the chain when the encoder changes.',
            '    target_link_libraries(${target} PRIVATE ${target}_smolv)\n'
            '    target_compile_definitions(${target} PRIVATE NARUTORISE_SHADER_CACHE_SPIRV=1)\n'
            '    if(IOS AND NARUTORISE_HOST_SMOLV_ENCODE)\n'
            '      set(_smolv_encode_cmd "${NARUTORISE_HOST_SMOLV_ENCODE}")\n'
            '      set(spirv_encoder "${NARUTORISE_HOST_SMOLV_ENCODE}")\n'
            '    else()\n'
            '      add_executable(${target}_smolv_encode "${tools}/smolv-encode.cpp")\n'
            '      target_link_libraries(${target}_smolv_encode PRIVATE ${target}_smolv)\n'
            '      set(_smolv_encode_cmd "$<TARGET_FILE:${target}_smolv_encode>")\n'
            '      set(spirv_encoder ${target}_smolv_encode)\n'
            '    endif()\n'
            '    set(spirv --spirv-val "${NARUTORISE_SPIRV_VAL}" --smolv-encode "${_smolv_encode_cmd}"\n'
            '              --passes "${passes}")\n'
            '    set(spirv_outputs "${out}/shader_cache_spirv.bin" "${out}/shader_manifest.json")'
        )
        text = text.replace(
            '      CMAKE_ARGS -DCMAKE_BUILD_TYPE=RelWithDebInfo "-DCMAKE_C_COMPILER=${c_compiler}"\n'
            '                 "-DCMAKE_CXX_COMPILER=${CMAKE_CXX_COMPILER}" "-DCMAKE_MAKE_PROGRAM=${CMAKE_MAKE_PROGRAM}"',
            '      CMAKE_ARGS -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_SYSTEM_NAME=Darwin\n'
            '                 -DCMAKE_OSX_SYSROOT=macosx -DCMAKE_OSX_ARCHITECTURES=arm64\n'
            '                 "-DCMAKE_C_COMPILER=/usr/bin/cc" "-DCMAKE_CXX_COMPILER=/usr/bin/c++"\n'
            '                 "-DCMAKE_MAKE_PROGRAM=${CMAKE_MAKE_PROGRAM}"'
        )
        text = text.replace(
            '--compressor "$<TARGET_FILE:${target}_shader_compress>"',
            '--compressor "${_shader_compress_cmd}"'
        )
        text = text.replace(
            '${scripts} ${spirv_encoder} ${pass_sources} ${target}_shader_compress',
            '${scripts} ${spirv_encoder} ${pass_sources} ${_shader_compress_dep}'
        )
        return text

    patch_file(target, transform, tag='SHADER_CACHE', is_cmake=True)


def patch_sdk_ios(sdk: Path):
    mem_posix = sdk / 'src/core/memory_posix.cpp'
    shm_open_re = re.compile(r'(?<![\w.>:])(?:::)?\bshm_open\s*\(')
    shm_unlink_re = re.compile(r'(?<![\w.>:])(?:::)?\bshm_unlink\s*\(')

    def transform_mem_shm(text: str) -> str:
        updated, c1 = _replace_code_lines(text, shm_open_re, lambda _: 'rex_ios_shm_open(')
        updated, c2 = _replace_code_lines(updated, shm_unlink_re, lambda _: 'rex_ios_shm_unlink(')
        if c1 or c2 or 'MAP_JIT' in text:
            return IOS_SHM_SHIM + updated
        return text

    patch_file(mem_posix, transform_mem_shm, tag='IOS_SHM_AND_MAPJIT_V2')

    patch_file(
        sdk / 'CMakeLists.txt',
        lambda t: t.replace(
            'set(REX_PLATFORM "mac-arm64")',
            'if(IOS)\n            set(REX_PLATFORM "ios-arm64")\n        else()\n            set(REX_PLATFORM "mac-arm64")\n        endif()'
        ),
        tag='SDK_PLATFORM_IOS',
        is_cmake=True,
    )

    def transform_thirdparty(text: str) -> str:
        text = text.replace(
            '    if(APPLE)\n        list(APPEND REQUIRED_SUBMODULES vulkan-loader moltenvk)\n    endif()',
            '    if(APPLE AND NOT IOS)\n        list(APPEND REQUIRED_SUBMODULES vulkan-loader moltenvk)\n    endif()'
        )
        text = text.replace(
            '    if(APPLE)\n        # Build the loader and MoltenVK revisions shipped by the pinned SDK.',
            '    if(APPLE AND NOT IOS)\n        # Build the loader and MoltenVK revisions shipped by the pinned SDK.'
        )
        return text

    patch_file(sdk / 'thirdparty/CMakeLists.txt', transform_thirdparty, tag='SDK_THIRDPARTY_IOS', is_cmake=True)

    tool_targets = {'rexcodegen', 'rexglue'}
    tool_target_re = re.compile(r'(?<![/\w.:-])(?:rexcodegen|rexglue)(?![/\w.:-])')
    desktop_vk_keywords = ('MoltenVK::MoltenVK', 'Vulkan::Loader', 'MoltenVK_icd.json', 'libvulkan')
    cmake_install_kws = {
        'EXPORT', 'RUNTIME', 'LIBRARY', 'ARCHIVE', 'OBJECTS', 'FRAMEWORK', 'BUNDLE',
        'PRIVATE_HEADER', 'PUBLIC_HEADER', 'RESOURCE', 'FILE_SET', 'CXX_MODULES_BMI',
        'INCLUDES', 'DESTINATION', 'COMPONENT', 'OPTIONAL', 'NAMELINK_COMPONENT',
    }

    def handle_prop_block(block: str) -> str:
        head = re.split(r'(?i)\bPROPERTIES\b', block, maxsplit=1)[0]
        if tool_target_re.search(head):
            end = '' if block.endswith('\n') else '\n'
            return f'if(NOT IOS)\n{block}{end}endif()\n'
        return block

    def handle_install_block(block: str) -> str:
        if any(k in block for k in desktop_vk_keywords):
            end = '' if block.endswith('\n') else '\n'
            return f'if(NOT IOS)\n{block}{end}endif()\n'
        m = re.search(r'(?i)\bTARGETS\b', block)
        if not m:
            return block
        target_spans = []
        for tok in re.finditer(r'[^\s()]+|\)', block[m.end():]):
            word = tok.group(0)
            if word == ')' or word.upper() in cmake_install_kws:
                break
            target_spans.append((m.end() + tok.start(), m.end() + tok.end(), word))
        matched_tools = [s for s in target_spans if s[2] in tool_targets]
        if not matched_tools:
            return block
        non_tool = [s for s in target_spans if s[2] not in tool_targets]
        end = '' if block.endswith('\n') else '\n'
        if not non_tool:
            return f'if(NOT IOS)\n{block}{end}endif()\n'
        stripped = block
        for start, stop, _ in reversed(matched_tools):
            stripped = stripped[:start] + stripped[stop:]
        return f'if(NOT IOS)\n{block}{end}else()\n{stripped}{end}endif()\n'

    def transform_install(text: str) -> str:
        text = _transform_cmake_blocks(
            text, ('set_target_properties', 'get_target_property', 'set_property'), handle_prop_block
        )
        text = _transform_cmake_blocks(text, ('install',), handle_install_block)
        return text

    patch_file(sdk / 'cmake/rexglue_install.cmake', transform_install, tag='SDK_INSTALL_IOS', is_cmake=True)

    def transform_sdl_ctx(text: str) -> str:
        needle = 'requested_driver = "cocoa";'
        if needle not in text:
            return text
        header = '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n'
        return header + text.replace(
            needle,
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  requested_driver = "uikit";\n'
            '#else\n'
            '  requested_driver = "cocoa";\n'
            '#endif'
        )

    patch_file(sdk / 'src/ui/windowed_app_context_sdl.cpp', transform_sdl_ctx, tag='SDL_UIKIT')

    def transform_vk_inst(text: str) -> str:
        needle = 'loader_candidates.emplace_back("libMoltenVK.dylib");'
        if needle not in text:
            return text
        header = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#include <mach-o/dyld.h>\n'
            '#include <cstdio>\n'
            '#include <cstring>\n'
            '#endif\n'
        )
        return header + text.replace(
            needle,
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  {\n'
            '    char exe_path[1024];\n'
            '    uint32_t exe_size = sizeof(exe_path);\n'
            '    if (_NSGetExecutablePath(exe_path, &exe_size) == 0) {\n'
            '      if (char* slash = std::strrchr(exe_path, \'/\')) {\n'
            '        *slash = 0;\n'
            '        char buf[1280];\n'
            '        std::snprintf(buf, sizeof(buf), "%s/Frameworks/MoltenVK.framework/MoltenVK", exe_path);\n'
            '        loader_candidates.emplace_back(buf);\n'
            '        std::snprintf(buf, sizeof(buf), "%s/libMoltenVK.dylib", exe_path);\n'
            '        loader_candidates.emplace_back(buf);\n'
            '      }\n'
            '    }\n'
            '  }\n'
            '  loader_candidates.emplace_back("@executable_path/Frameworks/MoltenVK.framework/MoltenVK");\n'
            '  loader_candidates.emplace_back("MoltenVK.framework/MoltenVK");\n'
            '#endif\n'
            '  loader_candidates.emplace_back("libMoltenVK.dylib");'
        )

    patch_file(sdk / 'src/ui/vulkan/vulkan_instance.cpp', transform_vk_inst, tag='VK_INST_IOS_V2')

    def transform_dynlib(text: str) -> str:
        text = re.sub(r'^/\* NARUTO_IOS_A19_DYNLIB_IOS(?:_V\d+)? \*/\n', '', text)
        helper = (
            '#include <TargetConditionals.h>\n'
            '#include <algorithm>\n'
            '#include <cctype>\n'
            '#include <cstdio>\n'
            '#include <dlfcn.h>\n'
            '#include <filesystem>\n'
            '#include <string>\n'
            '#include <unistd.h>\n'
            '#include <vector>\n'
            '#if defined(__APPLE__)\n'
            '#include <mach-o/dyld.h>\n'
            '#endif\n'
            'static bool rex_ios_try_dlopen(const std::filesystem::path& path, int flags, void*& out_handle) {\n'
            '  std::filesystem::path exe_dir;\n'
            '#if defined(__APPLE__)\n'
            '  char exe_buf[1024];\n'
            '  uint32_t exe_sz = sizeof(exe_buf);\n'
            '  if (_NSGetExecutablePath(exe_buf, &exe_sz) == 0) {\n'
            '    exe_dir = std::filesystem::path(exe_buf).parent_path();\n'
            '  }\n'
            '#endif\n'
            '  const auto raw_str = path.string();\n'
            '  const auto fname = path.filename().string();\n'
            '  const auto stem = path.stem().string();\n'
            '  auto to_lower = [](std::string s) {\n'
            '    std::transform(s.begin(), s.end(), s.begin(),\n'
            '                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });\n'
            '    return s;\n'
            '  };\n'
            '  const auto lower_fname = to_lower(fname);\n'
            '  const auto lower_stem = to_lower(stem);\n'
            '  std::vector<std::string> names;\n'
            '  auto add_name = [&](const std::string& n) {\n'
            '    if (!n.empty() && std::find(names.begin(), names.end(), n) == names.end()) {\n'
            '      names.push_back(n);\n'
            '    }\n'
            '  };\n'
            '  const bool is_dylib = (lower_fname.size() > 6 && lower_fname.compare(lower_fname.size() - 6, 6, ".dylib") == 0);\n'
            '  if (is_dylib) {\n'
            '    add_name(fname);\n'
            '    add_name(lower_fname);\n'
            '  } else {\n'
            '    add_name("lib" + fname + ".dylib");\n'
            '    add_name("lib" + lower_fname + ".dylib");\n'
            '  }\n'
            '  if (lower_stem.rfind("lib", 0) != 0) {\n'
            '    add_name("lib" + stem + ".dylib");\n'
            '    add_name("lib" + lower_stem + ".dylib");\n'
            '  }\n'
            '  if (lower_stem.rfind("narutorise_", 0) != 0 && lower_stem.rfind("libnarutorise_", 0) != 0) {\n'
            '    add_name("libnarutorise_" + lower_stem + ".dylib");\n'
            '  }\n'
            '  std::vector<std::string> candidates;\n'
            '  auto add_cand = [&](const std::string& c) {\n'
            '    if (!c.empty() && std::find(candidates.begin(), candidates.end(), c) == candidates.end()) {\n'
            '      candidates.push_back(c);\n'
            '    }\n'
            '  };\n'
            '  for (const auto& n : names) {\n'
            '    if (!exe_dir.empty()) add_cand((exe_dir / "Frameworks" / n).string());\n'
            '    add_cand("@rpath/" + n);\n'
            '    if (!exe_dir.empty()) add_cand((exe_dir / n).string());\n'
            '  }\n'
            '  add_cand(raw_str);\n'
            '  for (const auto& n : names) {\n'
            '    add_cand(n);\n'
            '  }\n'
            '  for (const auto& cand : candidates) {\n'
            '    (void)dlerror();\n'
            '    out_handle = dlopen(cand.c_str(), flags);\n'
            '    if (out_handle) {\n'
            '      std::fprintf(stderr, "[ios_dynlib] LOADED [%s] -> [%s]\\n", raw_str.c_str(), cand.c_str());\n'
            '      return true;\n'
            '    }\n'
            '    const char* err = dlerror();\n'
            '    if (cand == raw_str || cand.rfind("@rpath/", 0) == 0 || ::access(cand.c_str(), F_OK) == 0) {\n'
            '      std::fprintf(stderr, "[ios_dynlib] try [%s] failed: %s\\n", cand.c_str(), err ? err : "unknown");\n'
            '    }\n'
            '  }\n'
            '  std::fprintf(stderr, "[ios_dynlib] FAILED [%s] (exe_dir=[%s])\\n", raw_str.c_str(), exe_dir.string().c_str());\n'
            '  return false;\n'
            '}\n'
        )
        flags_re = re.compile(r'(^[ \t]*int\s+flags\s*=\s*[^\n;]+;[ \t]*\n)', re.MULTILINE)
        if flags_re.search(text):
            updated = flags_re.sub(
                r'\1#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
                r'  return rex_ios_try_dlopen(path, flags, handle_);\n'
                r'#endif\n',
                text,
                count=1,
            )
            return helper + updated
        tail_re = re.compile(r'(^[ \t]*handle_\s*=\s*dlopen\(\s*path\.c_str\(\)\s*,\s*flags\s*\)\s*;)', re.MULTILINE)
        if tail_re.search(text):
            updated = tail_re.sub(
                r'#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
                r'  return rex_ios_try_dlopen(path, flags, handle_);\n'
                r'#else\n'
                r'\1\n'
                r'#endif',
                text,
                count=1,
            )
            return helper + updated
        return text

    patch_file(sdk / 'src/core/dynlib_posix.cpp', transform_dynlib, tag='DYNLIB_IOS_V4')

    def transform_gpu_plugin_loader(text: str) -> str:
        old = (
            '  auto path = rex::filesystem::GetExecutableFolder() / PluginFileName(name);\n'
            '  if (!std::filesystem::exists(path)) {'
        )
        if old not in text:
            return text
        new = (
            '  auto path = rex::filesystem::GetExecutableFolder() / PluginFileName(name);\n'
            '  if (!std::filesystem::exists(path)) {\n'
            '    auto fw_path = rex::filesystem::GetExecutableFolder() / "Frameworks" / PluginFileName(name);\n'
            '    if (std::filesystem::exists(fw_path)) {\n'
            '      path = std::move(fw_path);\n'
            '    }\n'
            '  }\n'
            '  if (!std::filesystem::exists(path)) {'
        )
        return text.replace(old, new, 1)

    patch_file(sdk / 'src/system/gpu_plugin_loader.cpp', transform_gpu_plugin_loader, tag='GPU_PLUGIN_FRAMEWORKS_IOS')


def patch_app_cmake(pc: Path):
    cmakelists = pc / 'app/CMakeLists.txt'
    snippet = (
        '\nif(IOS AND NOT TARGET rex::rexglue AND NARUTORISE_HOST_REXGLUE)\n'
        '    add_executable(rex::rexglue IMPORTED GLOBAL)\n'
        '    set_target_properties(rex::rexglue PROPERTIES IMPORTED_LOCATION "${NARUTORISE_HOST_REXGLUE}")\n'
        'endif()\n'
    )
    mac_fw_re = re.compile(r'\b(?:Cocoa|AppKit|IOKit|Carbon)\b')
    manifest_re = re.compile(r'narutorise_manifest\.toml\b')

    def rewrite_ios_frameworks(block: str) -> str:
        ios_b = block
        ios_b = re.sub(r'"-framework\s+Cocoa"', '"-framework UIKit" "-framework Foundation"', ios_b)
        ios_b = re.sub(r'"-framework\s+AppKit"', '"-framework UIKit"', ios_b)
        ios_b = re.sub(r'"-framework\s+(?:IOKit|Carbon)"', '', ios_b)
        ios_b = re.sub(r'-framework\s+Cocoa\b', '-framework UIKit -framework Foundation', ios_b)
        ios_b = re.sub(r'-framework\s+AppKit\b', '-framework UIKit', ios_b)
        ios_b = re.sub(r'-framework\s+(?:IOKit|Carbon)\b', '', ios_b)
        return ios_b

    def transform(text: str) -> str:
        inserted = [False]

        def handle_find_pkg(block: str) -> str:
            if not inserted[0] and re.search(r'(?i)\brexglue\b', block):
                inserted[0] = True
                return block + snippet
            return block

        def handle_link_libs(block: str) -> str:
            if not mac_fw_re.search(block):
                return block
            ios_block = rewrite_ios_frameworks(block)
            if ios_block == block:
                return block
            end = '' if block.endswith('\n') else '\n'
            return f'if(IOS)\n{ios_block}{end}else()\n{block}{end}endif()\n'

        updated = _transform_cmake_blocks(text, ('find_package',), handle_find_pkg)
        updated = _transform_cmake_blocks(updated, ('target_link_libraries',), handle_link_libs)
        updated = manifest_re.sub('narutorise_manifest.ios.toml', updated)
        recomp_flags_snippet = (
            '\nif(IOS)\n'
            '    file(GLOB_RECURSE _naruto_ios_recomp_srcs "${CMAKE_CURRENT_SOURCE_DIR}/generated/*_recomp.*.cpp")\n'
            '    if(_naruto_ios_recomp_srcs)\n'
            '        set_source_files_properties(${_naruto_ios_recomp_srcs} PROPERTIES COMPILE_OPTIONS "-fno-strict-aliasing;-ffp-contract=off")\n'
            '    endif()\n'
            'endif()\n'
        )
        if not inserted[0]:
            updated = updated + snippet
        if "_naruto_ios_recomp_srcs" not in updated:
            updated = updated + recomp_flags_snippet
        return updated

    patch_file(cmakelists, transform, tag='APP_CMAKE_IOS_V4', is_cmake=True)

    cmake_dir = pc / 'app/cmake'
    if cmake_dir.is_dir():
        for cf in cmake_dir.glob('*.cmake'):
            if 'narutorise_manifest.toml' in cf.read_text(errors='replace'):
                patch_file(
                    cf,
                    lambda t: manifest_re.sub('narutorise_manifest.ios.toml', t),
                    tag='APP_CMAKE_MANIFEST_IOS',
                    is_cmake=True,
                )


def hook_ios_vpad(root: Path, pc: Path):
    src = root / 'ios_vpad.mm'
    if not src.is_file():
        print('[PATCH][WARN] ios_vpad.mm не найден, пропускаю', flush=True)
        return
    dst = pc / 'app/src/ios_vpad.mm'
    shutil.copy2(src, dst)

    cmakelists = pc / 'app/CMakeLists.txt'

    def transform(text: str) -> str:
        if 'src/ios_vpad.mm' in text:
            extra = []
            if '-fobjc-arc' not in text:
                extra.append('    set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/src/ios_vpad.mm" PROPERTIES COMPILE_OPTIONS "-fobjc-arc")')
            if '"-framework QuartzCore"' not in text:
                extra.append('    target_link_libraries(narutorise PRIVATE "-framework QuartzCore")')
            if '"-framework CoreHaptics"' not in text:
                extra.append('    target_link_libraries(narutorise PRIVATE "-framework CoreHaptics")')
            if not extra:
                return text
            return text + '\nif(IOS)\n' + '\n'.join(extra) + '\nendif()\n'
        return (
            text + '\n'
            'if(IOS)\n'
            '    target_sources(narutorise PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src/ios_vpad.mm")\n'
            '    set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/src/ios_vpad.mm" PROPERTIES COMPILE_OPTIONS "-fobjc-arc")\n'
            '    target_link_libraries(narutorise PRIVATE "-framework GameController" "-framework QuartzCore" "-framework CoreHaptics")\n'
            'endif()\n'
        )

    patch_file(cmakelists, transform, tag='IOS_VPAD_V4', is_cmake=True)


def hook_ios_bootstrap(root: Path, pc: Path):
    src = root / 'ios_bootstrap.c'
    if not src.is_file():
        print('[PATCH][WARN] ios_bootstrap.c не найден, пропускаю', flush=True)
        return
    dst = pc / 'app/src/ios_bootstrap.c'
    shutil.copy2(src, dst)

    cmakelists = pc / 'app/CMakeLists.txt'

    def transform(text: str) -> str:
        return (
            text + '\n'
            'if(IOS)\n'
            '    target_sources(narutorise PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src/ios_bootstrap.c")\n'
            'endif()\n'
        )

    patch_file(cmakelists, transform, tag='IOS_BOOTSTRAP', is_cmake=True)


def patch_skip_desktop_vulkan_copy(pc: Path, sdk: Path):
    needles = ('libvulkan.1.dylib', 'MoltenVK_icd.json', 'vulkan/share/vulkan', 'vulkan/lib')

    def handle_custom_cmd(block: str) -> str:
        if any(n in block for n in needles):
            end = '' if block.endswith('\n') else '\n'
            return f'if(NOT IOS)\n{block}{end}endif()\n'
        return block

    cmake_files = [pc / 'app/CMakeLists.txt']
    for folder in (pc / 'app/cmake', pc / 'tools/native-renderer', sdk / 'cmake'):
        if folder.is_dir():
            cmake_files.extend(folder.glob('*.cmake'))

    for cf in cmake_files:
        if not cf.is_file():
            continue
        raw = cf.read_text(errors='replace')
        if any(n in raw for n in needles):
            patch_file(
                cf,
                lambda t: _transform_cmake_blocks(t, ('add_custom_command',), handle_custom_cmd),
                tag='IOS_SKIP_DESKTOP_VULKAN_COPY',
                is_cmake=True,
                quiet_miss=True,
            )


def patch_present_diag(pc: Path):
    target = pc / 'app/src/gpu/d3d/present.cpp'

    def transform(text: str) -> str:
        needle = '  window_attached.store(true);\n'
        if needle not in text:
            return text
        hdr = '' if '<cstdio>' in text else '#include <cstdio>\n'
        return hdr + text.replace(
            needle,
            '  std::fprintf(stderr, "[ios_present] AttachPresentation OK %s\\n", platform::WindowFacts(window).c_str());\n'
            + needle,
            1,
        )

    patch_file(target, transform, tag='PRESENT_DIAG_IOS_V2', quiet_miss=True)


def patch_plume_fps_hook(plume: Path):
    target = plume / 'plume_vulkan.cpp'

    def transform(text: str) -> str:
        text = re.sub(r'^/\* NARUTO_IOS_A19_PLUME_(?:FPS_HOOK|LIFECYCLE_AND_FPS)_V\d+ \*/\n', '', text)
        ns_re = re.compile(r'^[ \t]*namespace\s+plume\b', re.MULTILINE)
        m = ns_re.search(text)
        if not m:
            return text

        bridge = (
            '\n#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#endif\n'
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '#include <algorithm>\n'
            '#include <atomic>\n'
            '#include <cstdint>\n'
            '#include <cstdio>\n'
            '#include <cstdlib>\n'
            '#include <cstring>\n'
            '#include <mutex>\n'
            '#include <pthread.h>\n'
            '#include <time.h>\n'
            '#include <vector>\n'
            'extern "C" void naruto_ios_gpu_register_idle_fn(void (*fn)(void*), void* ctx);\n'
            'extern "C" void naruto_ios_gpu_enter(void);\n'
            'extern "C" void naruto_ios_gpu_leave(void);\n'
            'extern "C" void naruto_ios_gpu_wait_if_paused(void);\n'
            'extern "C" bool naruto_ios_gpu_is_paused(void);\n'
            'extern "C" uint64_t naruto_ios_gpu_pause_epoch(void);\n'
            'extern "C" void naruto_ios_note_frame_present(void);\n'
            'extern "C" void naruto_ios_get_target_swapchain_info(uint32_t* outW, uint32_t* outH, float* outEffectiveScale, float* outNativeScale);\n'
            'namespace {\n'
            'struct NarutoIOSVkDeviceEntry {\n'
            '  VkDevice dev;\n'
            '  PFN_vkDeviceWaitIdle waitIdle;\n'
            '};\n'
            'std::mutex& naruto_ios_vk_devices_mtx() {\n'
            '  static std::mutex m;\n'
            '  return m;\n'
            '}\n'
            'std::vector<NarutoIOSVkDeviceEntry>& naruto_ios_vk_devices() {\n'
            '  static std::vector<NarutoIOSVkDeviceEntry> v;\n'
            '  return v;\n'
            '}\n'
            'std::atomic<PFN_vkGetInstanceProcAddr> g_real_vkGetInstanceProcAddr{nullptr};\n'
            'std::atomic<PFN_vkGetDeviceProcAddr> g_real_vkGetDeviceProcAddr{nullptr};\n'
            'std::atomic<PFN_vkCreateDevice> g_real_vkCreateDevice{nullptr};\n'
            'std::atomic<PFN_vkDestroyDevice> g_real_vkDestroyDevice{nullptr};\n'
            'std::atomic<PFN_vkDeviceWaitIdle> g_real_vkDeviceWaitIdle{nullptr};\n'
            'std::atomic<PFN_vkQueueWaitIdle> g_real_vkQueueWaitIdle{nullptr};\n'
            'std::atomic<PFN_vkQueueSubmit> g_real_vkQueueSubmit{nullptr};\n'
            'std::atomic<PFN_vkWaitForFences> g_real_vkWaitForFences{nullptr};\n'
            'std::atomic<PFN_vkGetFenceStatus> g_real_vkGetFenceStatus{nullptr};\n'
            'std::atomic<PFN_vkCreateImage> g_real_vkCreateImage{nullptr};\n'
            'std::atomic<PFN_vkCreateRenderPass> g_real_vkCreateRenderPass{nullptr};\n'
            'std::atomic<PFN_vkDestroyRenderPass> g_real_vkDestroyRenderPass{nullptr};\n'
            'std::atomic<PFN_vkCmdBeginRenderPass> g_real_vkCmdBeginRenderPass{nullptr};\n'
            'std::atomic<PFN_vkCmdDraw> g_real_vkCmdDraw{nullptr};\n'
            'std::atomic<PFN_vkCmdDrawIndexed> g_real_vkCmdDrawIndexed{nullptr};\n'
            'std::atomic<PFN_vkCmdDrawIndirect> g_real_vkCmdDrawIndirect{nullptr};\n'
            'std::atomic<PFN_vkCmdDrawIndexedIndirect> g_real_vkCmdDrawIndexedIndirect{nullptr};\n'
            'std::atomic<PFN_vkCmdDispatch> g_real_vkCmdDispatch{nullptr};\n'
            'std::atomic<PFN_vkCmdPipelineBarrier> g_real_vkCmdPipelineBarrier{nullptr};\n'
            'std::atomic<PFN_vkCmdCopyImage> g_real_vkCmdCopyImage{nullptr};\n'
            'std::atomic<PFN_vkCmdCopyImageToBuffer> g_real_vkCmdCopyImageToBuffer{nullptr};\n'
            'std::atomic<PFN_vkCmdBlitImage> g_real_vkCmdBlitImage{nullptr};\n'
            'std::atomic<PFN_vkCmdResolveImage> g_real_vkCmdResolveImage{nullptr};\n'
            'std::atomic<PFN_vkCmdCopyBuffer> g_real_vkCmdCopyBuffer{nullptr};\n'
            'std::atomic<PFN_vkCreateGraphicsPipelines> g_real_vkCreateGraphicsPipelines{nullptr};\n'
            '#if defined(VK_KHR_swapchain)\n'
            'std::atomic<PFN_vkQueuePresentKHR> g_real_vkQueuePresentKHR{nullptr};\n'
            'std::atomic<PFN_vkAcquireNextImageKHR> g_real_vkAcquireNextImageKHR{nullptr};\n'
            'std::atomic<PFN_vkCreateSwapchainKHR> g_real_vkCreateSwapchainKHR{nullptr};\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_2)\n'
            'std::atomic<PFN_vkWaitSemaphores> g_real_vkWaitSemaphores{nullptr};\n'
            'std::atomic<PFN_vkCreateRenderPass2> g_real_vkCreateRenderPass2{nullptr};\n'
            'std::atomic<PFN_vkCmdBeginRenderPass2> g_real_vkCmdBeginRenderPass2{nullptr};\n'
            '#endif\n'
            '#if defined(VK_KHR_timeline_semaphore)\n'
            'std::atomic<PFN_vkWaitSemaphoresKHR> g_real_vkWaitSemaphoresKHR{nullptr};\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_3)\n'
            'std::atomic<PFN_vkQueueSubmit2> g_real_vkQueueSubmit2{nullptr};\n'
            'std::atomic<PFN_vkCmdBeginRendering> g_real_vkCmdBeginRendering{nullptr};\n'
            'std::atomic<PFN_vkCmdPipelineBarrier2> g_real_vkCmdPipelineBarrier2{nullptr};\n'
            '#endif\n'
            '#if defined(VK_KHR_synchronization2)\n'
            'std::atomic<PFN_vkQueueSubmit2KHR> g_real_vkQueueSubmit2KHR{nullptr};\n'
            'std::atomic<PFN_vkCmdPipelineBarrier2KHR> g_real_vkCmdPipelineBarrier2KHR{nullptr};\n'
            '#endif\n'
            '#if defined(VK_KHR_dynamic_rendering)\n'
            'std::atomic<PFN_vkCmdBeginRenderingKHR> g_real_vkCmdBeginRenderingKHR{nullptr};\n'
            '#endif\n'
            'std::atomic<uint32_t> g_lastSwapchainW{0};\n'
            'std::atomic<uint32_t> g_lastSwapchainH{0};\n'
            'std::atomic<uint32_t> g_swapchainCreateCount{0};\n'
            'std::atomic<uint32_t> g_suboptimalMaskLogs{0};\n'
            'std::atomic<uint32_t> g_outOfDateLogs{0};\n'
            'std::atomic<uint32_t> g_msaaImgDiagLogs{0};\n'
            'std::atomic<uint32_t> g_msaaImgTotal{0};\n'
            'std::atomic<uint32_t> g_rpCreateLogs{0};\n'
            '// Lightweight per-window Vulkan profiler counters (flushed every 120 frames)\n'
            'std::atomic<uint32_t> g_profFrames{0};\n'
            'std::atomic<uint64_t> g_profWinStartNs{0};\n'
            'std::atomic<uint64_t> g_profSubmitNs{0};\n'
            'std::atomic<uint64_t> g_profWaitNs{0};\n'
            'std::atomic<uint64_t> g_profAcqNs{0};\n'
            'std::atomic<uint64_t> g_profPresNs{0};\n'
            'std::atomic<uint32_t> g_profSubmits{0};\n'
            'std::atomic<uint32_t> g_profRPasses{0};\n'
            'std::atomic<uint32_t> g_profDynRPasses{0};\n'
            'std::atomic<uint32_t> g_profDraws{0};\n'
            'std::atomic<uint32_t> g_profDispatches{0};\n'
            'std::atomic<uint32_t> g_profBarriers{0};\n'
            'std::atomic<uint32_t> g_profCopies{0};\n'
            'std::atomic<uint32_t> g_profReadbacks{0};\n'
            'std::atomic<uint32_t> g_profBlits{0};\n'
            'std::atomic<uint32_t> g_profResolves{0};\n'
            'std::atomic<uint32_t> g_profCLoad{0};\n'
            'std::atomic<uint32_t> g_profCStore{0};\n'
            'std::atomic<uint32_t> g_profDLoad{0};\n'
            'std::atomic<uint32_t> g_profDStore{0};\n'
            'std::atomic<uint32_t> g_profRpResolve{0};\n'
            'std::atomic<uint32_t> g_profBufCopies{0};\n'
            'std::atomic<uint32_t> g_profPsoNew{0};\n'
            'std::atomic<uint32_t> g_profCClr{0};\n'
            'std::atomic<uint32_t> g_profCDC{0};\n'
            '// Lock-free RenderPass metadata cache (256 slots)\n'
            'constexpr uint32_t kRpCacheMask = 255u;\n'
            'std::atomic<uint64_t> g_rpCacheKeys[256];\n'
            'std::atomic<uint32_t> g_rpCacheFlags[256];\n'
            'enum : uint32_t {\n'
            '  kRpFlagCLoad   = 1u << 0,\n'
            '  kRpFlagCStore  = 1u << 1,\n'
            '  kRpFlagDLoad   = 1u << 2,\n'
            '  kRpFlagDStore  = 1u << 3,\n'
            '  kRpFlagResolve = 1u << 4,\n'
            '  kRpFlagMsaa    = 1u << 5,\n'
            '  kRpFlagCClr    = 1u << 6,\n'
            '  kRpFlagCDC     = 1u << 7,\n'
            '};\n'
            'inline bool naruto_ios_drop_depth_store() {\n'
            '  static int cached = -1;\n'
            '  if (cached < 0) {\n'
            '    const char* v = std::getenv("NARUTO_IOS_DROP_DEPTH_STORE");\n'
            '    cached = (v && v[0] == \'1\') ? 1 : 0;\n'
            '  }\n'
            '  return cached != 0;\n'
            '}\n'
            'inline bool naruto_ios_is_depth_format(VkFormat fmt) {\n'
            '  switch (fmt) {\n'
            '    case VK_FORMAT_D16_UNORM:\n'
            '    case VK_FORMAT_X8_D24_UNORM_PACK32:\n'
            '    case VK_FORMAT_D32_SFLOAT:\n'
            '    case VK_FORMAT_S8_UINT:\n'
            '    case VK_FORMAT_D16_UNORM_S8_UINT:\n'
            '    case VK_FORMAT_D24_UNORM_S8_UINT:\n'
            '    case VK_FORMAT_D32_SFLOAT_S8_UINT:\n'
            '      return true;\n'
            '    default:\n'
            '      return false;\n'
            '  }\n'
            '}\n'
            'inline void naruto_ios_rp_cache_erase(VkRenderPass rp) {\n'
            '  const uint64_t k = reinterpret_cast<uint64_t>(rp);\n'
            '  if (k == 0) return;\n'
            '  uint32_t idx = static_cast<uint32_t>((k ^ (k >> 16)) & kRpCacheMask);\n'
            '  for (uint32_t i = 0; i < 8u; ++i) {\n'
            '    const uint32_t slot = (idx + i) & kRpCacheMask;\n'
            '    if (g_rpCacheKeys[slot].load(std::memory_order_acquire) == k) {\n'
            '      g_rpCacheKeys[slot].store(0, std::memory_order_release);\n'
            '      g_rpCacheFlags[slot].store(0, std::memory_order_release);\n'
            '      return;\n'
            '    }\n'
            '  }\n'
            '}\n'
            'inline void naruto_ios_rp_cache_put(VkRenderPass rp, uint32_t flags) {\n'
            '  const uint64_t k = reinterpret_cast<uint64_t>(rp);\n'
            '  if (k == 0) return;\n'
            '  uint32_t idx = static_cast<uint32_t>((k ^ (k >> 16)) & kRpCacheMask);\n'
            '  for (uint32_t i = 0; i < 8u; ++i) {\n'
            '    const uint32_t slot = (idx + i) & kRpCacheMask;\n'
            '    const uint64_t cur = g_rpCacheKeys[slot].load(std::memory_order_relaxed);\n'
            '    if (cur == 0 || cur == k || i == 7u) {\n'
            '      g_rpCacheFlags[slot].store(flags, std::memory_order_release);\n'
            '      g_rpCacheKeys[slot].store(k, std::memory_order_release);\n'
            '      return;\n'
            '    }\n'
            '  }\n'
            '}\n'
            'struct NarutoIOSCmdProfTls {\n'
            '  uint32_t rpasses = 0, dynRpasses = 0, draws = 0, dispatches = 0, barriers = 0;\n'
            '  uint32_t copies = 0, readbacks = 0, blits = 0, resolves = 0, bufCopies = 0;\n'
            '  uint32_t cLoad = 0, cClr = 0, cDC = 0, cStore = 0, dLoad = 0, dStore = 0, rpRes = 0;\n'
            '};\n'
            'thread_local NarutoIOSCmdProfTls g_tlsProf{};\n'
            'inline bool naruto_ios_vk_prof_enabled() {\n'
            '  static int cached = -1;\n'
            '  if (cached < 0) {\n'
            '    const char* v = std::getenv("NARUTO_IOS_VK_PROF");\n'
            '    cached = (v && v[0] == \'0\') ? 0 : 1;\n'
            '  }\n'
            '  return cached != 0;\n'
            '}\n'
            'inline void naruto_ios_flush_tls_prof() {\n'
            '  auto& t = g_tlsProf;\n'
            '  if (t.draws)      { g_profDraws.fetch_add(t.draws, std::memory_order_relaxed); t.draws = 0; }\n'
            '  if (t.rpasses)    { g_profRPasses.fetch_add(t.rpasses, std::memory_order_relaxed); t.rpasses = 0; }\n'
            '  if (t.dynRpasses) { g_profDynRPasses.fetch_add(t.dynRpasses, std::memory_order_relaxed); t.dynRpasses = 0; }\n'
            '  if (t.dispatches) { g_profDispatches.fetch_add(t.dispatches, std::memory_order_relaxed); t.dispatches = 0; }\n'
            '  if (t.barriers)   { g_profBarriers.fetch_add(t.barriers, std::memory_order_relaxed); t.barriers = 0; }\n'
            '  if (t.copies)     { g_profCopies.fetch_add(t.copies, std::memory_order_relaxed); t.copies = 0; }\n'
            '  if (t.readbacks)  { g_profReadbacks.fetch_add(t.readbacks, std::memory_order_relaxed); t.readbacks = 0; }\n'
            '  if (t.blits)      { g_profBlits.fetch_add(t.blits, std::memory_order_relaxed); t.blits = 0; }\n'
            '  if (t.resolves)   { g_profResolves.fetch_add(t.resolves, std::memory_order_relaxed); t.resolves = 0; }\n'
            '  if (t.bufCopies)  { g_profBufCopies.fetch_add(t.bufCopies, std::memory_order_relaxed); t.bufCopies = 0; }\n'
            '  if (t.cLoad)      { g_profCLoad.fetch_add(t.cLoad, std::memory_order_relaxed); t.cLoad = 0; }\n'
            '  if (t.cClr)       { g_profCClr.fetch_add(t.cClr, std::memory_order_relaxed); t.cClr = 0; }\n'
            '  if (t.cDC)        { g_profCDC.fetch_add(t.cDC, std::memory_order_relaxed); t.cDC = 0; }\n'
            '  if (t.cStore)     { g_profCStore.fetch_add(t.cStore, std::memory_order_relaxed); t.cStore = 0; }\n'
            '  if (t.dLoad)      { g_profDLoad.fetch_add(t.dLoad, std::memory_order_relaxed); t.dLoad = 0; }\n'
            '  if (t.dStore)     { g_profDStore.fetch_add(t.dStore, std::memory_order_relaxed); t.dStore = 0; }\n'
            '  if (t.rpRes)      { g_profRpResolve.fetch_add(t.rpRes, std::memory_order_relaxed); t.rpRes = 0; }\n'
            '}\n'
            'inline void naruto_ios_rp_cache_note_begin(VkRenderPass rp) {\n'
            '  const uint64_t k = reinterpret_cast<uint64_t>(rp);\n'
            '  if (k == 0) return;\n'
            '  uint32_t idx = static_cast<uint32_t>((k ^ (k >> 16)) & kRpCacheMask);\n'
            '  for (uint32_t i = 0; i < 8u; ++i) {\n'
            '    const uint32_t slot = (idx + i) & kRpCacheMask;\n'
            '    if (g_rpCacheKeys[slot].load(std::memory_order_relaxed) == k) {\n'
            '      const uint32_t f = g_rpCacheFlags[slot].load(std::memory_order_relaxed);\n'
            '      if (f & kRpFlagCLoad)   ++g_tlsProf.cLoad;\n'
            '      if (f & kRpFlagCStore)  ++g_tlsProf.cStore;\n'
            '      if (f & kRpFlagDLoad)   ++g_tlsProf.dLoad;\n'
            '      if (f & kRpFlagDStore)  ++g_tlsProf.dStore;\n'
            '      if (f & kRpFlagResolve) ++g_tlsProf.rpRes;\n'
            '      if (f & kRpFlagCClr)    ++g_tlsProf.cClr;\n'
            '      if (f & kRpFlagCDC)     ++g_tlsProf.cDC;\n'
            '      return;\n'
            '    }\n'
            '  }\n'
            '}\n'
            'inline void naruto_ios_prof_on_present() {\n'
            '  const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '  uint64_t startNs = g_profWinStartNs.load(std::memory_order_relaxed);\n'
            '  if (startNs == 0) {\n'
            '    g_profWinStartNs.compare_exchange_strong(startNs, nowNs, std::memory_order_relaxed);\n'
            '    return;\n'
            '  }\n'
            '  const uint32_t f = g_profFrames.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '  if (f < 120u && (nowNs - startNs) < 3000000000ULL) return;\n'
            '  if (!g_profWinStartNs.compare_exchange_strong(startNs, nowNs, std::memory_order_acq_rel)) return;\n'
            '  const uint32_t frames = g_profFrames.exchange(0, std::memory_order_relaxed);\n'
            '  const double dtSec = static_cast<double>(nowNs - startNs) / 1e9;\n'
            '  if (frames == 0 || dtSec <= 0.05) return;\n'
            '  const double invF = 1.0 / static_cast<double>(frames);\n'
            '  const double fps = static_cast<double>(frames) / dtSec;\n'
            '  const double subMs  = (static_cast<double>(g_profSubmitNs.exchange(0, std::memory_order_relaxed)) / 1e6) * invF;\n'
            '  const double waitMs = (static_cast<double>(g_profWaitNs.exchange(0, std::memory_order_relaxed)) / 1e6) * invF;\n'
            '  const double acqMs  = (static_cast<double>(g_profAcqNs.exchange(0, std::memory_order_relaxed)) / 1e6) * invF;\n'
            '  const double presMs = (static_cast<double>(g_profPresNs.exchange(0, std::memory_order_relaxed)) / 1e6) * invF;\n'
            '  const double sub    = static_cast<double>(g_profSubmits.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double rp     = static_cast<double>(g_profRPasses.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double dynRp  = static_cast<double>(g_profDynRPasses.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double draws  = static_cast<double>(g_profDraws.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double disp   = static_cast<double>(g_profDispatches.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double bar    = static_cast<double>(g_profBarriers.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double copy   = static_cast<double>(g_profCopies.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double rb     = static_cast<double>(g_profReadbacks.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double blit   = static_cast<double>(g_profBlits.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double res    = static_cast<double>(g_profResolves.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double cLoad  = static_cast<double>(g_profCLoad.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double cStore = static_cast<double>(g_profCStore.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double dLoad  = static_cast<double>(g_profDLoad.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double dStore = static_cast<double>(g_profDStore.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double rpRes  = static_cast<double>(g_profRpResolve.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double bufCp  = static_cast<double>(g_profBufCopies.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double cClr   = static_cast<double>(g_profCClr.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const double cDC    = static_cast<double>(g_profCDC.exchange(0, std::memory_order_relaxed)) * invF;\n'
            '  const uint32_t psoN = g_profPsoNew.exchange(0, std::memory_order_relaxed);\n'
            '  const uint32_t msaaCnt = g_msaaImgTotal.load(std::memory_order_relaxed);\n'
            '  std::fprintf(stderr,\n'
            '               "[ios_vk_prof] fps=%.1f (%.1fms) | cpu: sub=%.1fms wait=%.1fms acq=%.1fms pres=%.1fms | "\n'
            '               "frame: sub=%.1f rp=%.1f(dyn=%.1f) draws=%.0f disp=%.1f bar=%.1f copy=%.1f bcp=%.1f rb=%.1f blit=%.1f res=%.1f | "\n'
            '               "tbdr: cL=%.1f cClr=%.1f cDC=%.1f cS=%.1f dL=%.1f dS=%.1f rpRes=%.1f psoNew=%u msaaImgs=%u\\n",\n'
            '               fps, 1000.0 / fps, subMs, waitMs, acqMs, presMs,\n'
            '               sub, rp, dynRp, draws, disp, bar, copy, bufCp, rb, blit, res,\n'
            '               cLoad, cClr, cDC, cStore, dLoad, dStore, rpRes, psoN, msaaCnt);\n'
            '}\n'
            'inline void naruto_ios_boost_render_thread_once() {\n'
            '  thread_local bool boosted = false;\n'
            '  if (__builtin_expect(!boosted, 0)) {\n'
            '    boosted = true;\n'
            '    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);\n'
            '  }\n'
            '}\n'
            'bool naruto_ios_should_mask_suboptimal() {\n'
            '  static int cached = -1;\n'
            '  if (cached < 0) {\n'
            '    const char* v = std::getenv("NARUTO_IOS_MASK_SUBOPTIMAL");\n'
            '    cached = (v && v[0] == \'0\') ? 0 : 1;\n'
            '  }\n'
            '  if (!cached) return false;\n'
            '  const uint32_t sw = g_lastSwapchainW.load(std::memory_order_acquire);\n'
            '  const uint32_t sh = g_lastSwapchainH.load(std::memory_order_acquire);\n'
            '  if (sw == 0 || sh == 0) return false;\n'
            '  uint32_t tw = 0, th = 0;\n'
            '  float eff = 2.0f, nat = 3.0f;\n'
            '  naruto_ios_get_target_swapchain_info(&tw, &th, &eff, &nat);\n'
            '  if (tw == 0 || th == 0) return true;\n'
            '  const bool swLand = (sw >= sh);\n'
            '  const uint32_t expW = swLand ? tw : th;\n'
            '  const uint32_t expH = swLand ? th : tw;\n'
            '  const uint32_t dw = (sw > expW) ? (sw - expW) : (expW - sw);\n'
            '  const uint32_t dh = (sh > expH) ? (sh - expH) : (expH - sh);\n'
            '  return (dw <= 16u && dh <= 16u);\n'
            '}\n'
            'void naruto_ios_vk_wait_all_idle(void*) {\n'
            '  std::vector<NarutoIOSVkDeviceEntry> devs;\n'
            '  {\n'
            '    std::lock_guard<std::mutex> lk(naruto_ios_vk_devices_mtx());\n'
            '    devs = naruto_ios_vk_devices();\n'
            '  }\n'
            '  size_t drained = 0;\n'
            '  for (const auto& entry : devs) {\n'
            '    PFN_vkDeviceWaitIdle fn = entry.waitIdle ? entry.waitIdle : g_real_vkDeviceWaitIdle.load(std::memory_order_acquire);\n'
            '    if (entry.dev != VK_NULL_HANDLE && fn) {\n'
            '      fn(entry.dev);\n'
            '      ++drained;\n'
            '    }\n'
            '  }\n'
            '  std::fprintf(stderr, "[ios_lifecycle] vkDeviceWaitIdle drained %zu/%zu device(s)\\n", drained, devs.size());\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkCreateDevice(\n'
            '    VkPhysicalDevice phys, const VkDeviceCreateInfo* ci,\n'
            '    const VkAllocationCallbacks* alloc, VkDevice* outDev) {\n'
            '  auto fn = g_real_vkCreateDevice.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_INITIALIZATION_FAILED;\n'
            '  VkResult r = fn(phys, ci, alloc, outDev);\n'
            '  if (r == VK_SUCCESS && outDev && *outDev != VK_NULL_HANDLE) {\n'
            '    PFN_vkDeviceWaitIdle waitIdleFn = nullptr;\n'
            '    auto gdpa = g_real_vkGetDeviceProcAddr.load(std::memory_order_acquire);\n'
            '    if (gdpa) {\n'
            '      waitIdleFn = reinterpret_cast<PFN_vkDeviceWaitIdle>(gdpa(*outDev, "vkDeviceWaitIdle"));\n'
            '      if (waitIdleFn) g_real_vkDeviceWaitIdle.store(waitIdleFn, std::memory_order_release);\n'
            '    }\n'
            '    size_t total = 0;\n'
            '    {\n'
            '      std::lock_guard<std::mutex> lk(naruto_ios_vk_devices_mtx());\n'
            '      auto& devs = naruto_ios_vk_devices();\n'
            '      bool exists = false;\n'
            '      for (auto& e : devs) {\n'
            '        if (e.dev == *outDev) {\n'
            '          if (waitIdleFn) e.waitIdle = waitIdleFn;\n'
            '          exists = true;\n'
            '          break;\n'
            '        }\n'
            '      }\n'
            '      if (!exists) devs.push_back({*outDev, waitIdleFn});\n'
            '      total = devs.size();\n'
            '    }\n'
            '    naruto_ios_gpu_register_idle_fn(&naruto_ios_vk_wait_all_idle, nullptr);\n'
            '    std::fprintf(stderr, "[ios_lifecycle] Registered VkDevice %p (total=%zu, waitIdle=%p)\\n",\n'
            '                 (void*)*outDev, total, (void*)waitIdleFn);\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkDestroyDevice(\n'
            '    VkDevice dev, const VkAllocationCallbacks* alloc) {\n'
            '  {\n'
            '    std::lock_guard<std::mutex> lk(naruto_ios_vk_devices_mtx());\n'
            '    auto& devs = naruto_ios_vk_devices();\n'
            '    devs.erase(std::remove_if(devs.begin(), devs.end(),\n'
            '               [dev](const NarutoIOSVkDeviceEntry& e) { return e.dev == dev; }), devs.end());\n'
            '  }\n'
            '  auto fn = g_real_vkDestroyDevice.load(std::memory_order_acquire);\n'
            '  if (fn) fn(dev, alloc);\n'
            '}\n'
            'std::atomic<bool> g_loggedFirstSubmit{false};\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueueSubmit(\n'
            '    VkQueue queue, uint32_t submitCount, const VkSubmitInfo* pSubmits, VkFence fence) {\n'
            '  if (__builtin_expect(!g_loggedFirstSubmit.load(std::memory_order_relaxed), 0)) {\n'
            '    if (!g_loggedFirstSubmit.exchange(true, std::memory_order_relaxed)) {\n'
            '      std::fprintf(stderr, "[ios_lifecycle] First proxied vkQueueSubmit OK (queue=%p)\\n", (void*)queue);\n'
            '    }\n'
            '  }\n'
            '  naruto_ios_boost_render_thread_once();\n'
            '  naruto_ios_gpu_enter();\n'
            '  const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '  auto fn = g_real_vkQueueSubmit.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, submitCount, pSubmits, fence) : VK_ERROR_DEVICE_LOST;\n'
            '  g_profSubmitNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '  naruto_ios_flush_tls_prof();\n'
            '  g_profSubmits.fetch_add(1, std::memory_order_relaxed);\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '#if defined(VK_VERSION_1_3)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueueSubmit2(\n'
            '    VkQueue queue, uint32_t submitCount, const VkSubmitInfo2* pSubmits, VkFence fence) {\n'
            '  naruto_ios_boost_render_thread_once();\n'
            '  naruto_ios_gpu_enter();\n'
            '  const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '  auto fn = g_real_vkQueueSubmit2.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, submitCount, pSubmits, fence) : VK_ERROR_DEVICE_LOST;\n'
            '  g_profSubmitNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '  naruto_ios_flush_tls_prof();\n'
            '  g_profSubmits.fetch_add(1, std::memory_order_relaxed);\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_KHR_synchronization2)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueueSubmit2KHR(\n'
            '    VkQueue queue, uint32_t submitCount, const VkSubmitInfo2KHR* pSubmits, VkFence fence) {\n'
            '  naruto_ios_boost_render_thread_once();\n'
            '  naruto_ios_gpu_enter();\n'
            '  const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '  auto fn = g_real_vkQueueSubmit2KHR.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, submitCount, pSubmits, fence) : VK_ERROR_DEVICE_LOST;\n'
            '  g_profSubmitNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '  naruto_ios_flush_tls_prof();\n'
            '  g_profSubmits.fetch_add(1, std::memory_order_relaxed);\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_KHR_swapchain)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueuePresentKHR(\n'
            '    VkQueue queue, const VkPresentInfoKHR* pPresentInfo) {\n'
            '  naruto_ios_boost_render_thread_once();\n'
            '  naruto_ios_gpu_enter();\n'
            '  const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '  auto fn = g_real_vkQueuePresentKHR.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, pPresentInfo) : VK_ERROR_DEVICE_LOST;\n'
            '  g_profPresNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '  naruto_ios_gpu_leave();\n'
            '  if (r == VK_SUBOPTIMAL_KHR && naruto_ios_should_mask_suboptimal()) {\n'
            '    const uint32_t n = g_suboptimalMaskLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '    if (n <= 5u) {\n'
            '      std::fprintf(stderr, "[ios_swapchain] masked steady-state VK_SUBOPTIMAL_KHR in vkQueuePresentKHR (#%u)\\n", n);\n'
            '    }\n'
            '    r = VK_SUCCESS;\n'
            '  } else if (r == VK_ERROR_OUT_OF_DATE_KHR) {\n'
            '    const uint32_t n = g_outOfDateLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '    if (n <= 10u) {\n'
            '      std::fprintf(stderr, "[ios_swapchain] vkQueuePresentKHR returned VK_ERROR_OUT_OF_DATE_KHR (#%u)\\n", n);\n'
            '    }\n'
            '  }\n'
            '  if (r == VK_SUCCESS || r == VK_SUBOPTIMAL_KHR) {\n'
            '    naruto_ios_note_frame_present();\n'
            '    naruto_ios_prof_on_present();\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkAcquireNextImageKHR(\n'
            '    VkDevice device, VkSwapchainKHR swapchain, uint64_t timeout,\n'
            '    VkSemaphore semaphore, VkFence fence, uint32_t* pImageIndex) {\n'
            '  if (__builtin_expect(naruto_ios_gpu_is_paused(), 0)) naruto_ios_gpu_wait_if_paused();\n'
            '  const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '  auto fn = g_real_vkAcquireNextImageKHR.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(device, swapchain, timeout, semaphore, fence, pImageIndex) : VK_ERROR_DEVICE_LOST;\n'
            '  g_profAcqNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '  if (r == VK_SUBOPTIMAL_KHR && naruto_ios_should_mask_suboptimal()) {\n'
            '    const uint32_t n = g_suboptimalMaskLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '    if (n <= 5u) {\n'
            '      std::fprintf(stderr, "[ios_swapchain] masked steady-state VK_SUBOPTIMAL_KHR in vkAcquireNextImageKHR (#%u)\\n", n);\n'
            '    }\n'
            '    r = VK_SUCCESS;\n'
            '  } else if (r == VK_ERROR_OUT_OF_DATE_KHR) {\n'
            '    const uint32_t n = g_outOfDateLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '    if (n <= 10u) {\n'
            '      std::fprintf(stderr, "[ios_swapchain] vkAcquireNextImageKHR returned VK_ERROR_OUT_OF_DATE_KHR (#%u)\\n", n);\n'
            '    }\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkCreateSwapchainKHR(\n'
            '    VkDevice device, const VkSwapchainCreateInfoKHR* pCreateInfo,\n'
            '    const VkAllocationCallbacks* pAllocator, VkSwapchainKHR* pSwapchain) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  auto fn = g_real_vkCreateSwapchainKHR.load(std::memory_order_acquire);\n'
            '  if (!fn) { naruto_ios_gpu_leave(); return VK_ERROR_DEVICE_LOST; }\n'
            '  VkSwapchainCreateInfoKHR modCi;\n'
            '  const VkSwapchainCreateInfoKHR* useCi = pCreateInfo;\n'
            '  bool modifiedModeOrImgs = false;\n'
            '  uint32_t targetW = 0, targetH = 0;\n'
            '  float effScale = 2.0f, nativeScale = 3.0f;\n'
            '  if (pCreateInfo) {\n'
            '    modCi = *pCreateInfo;\n'
            '    naruto_ios_get_target_swapchain_info(&targetW, &targetH, &effScale, &nativeScale);\n'
            '    if (targetW >= 320u && targetH >= 240u && effScale < nativeScale - 0.05f) {\n'
            '      const bool isLandscape = (modCi.imageExtent.width >= modCi.imageExtent.height);\n'
            '      const uint32_t maxW = isLandscape ? targetW : targetH;\n'
            '      const uint32_t maxH = isLandscape ? targetH : targetW;\n'
            '      if (modCi.imageExtent.width > maxW + 16u || modCi.imageExtent.height > maxH + 16u) {\n'
            '        modCi.imageExtent.width = maxW;\n'
            '        modCi.imageExtent.height = maxH;\n'
            '        useCi = &modCi;\n'
            '      }\n'
            '    }\n'
            '    const char* envVsync = std::getenv("NARUTO_IOS_VSYNC");\n'
            '    const bool forceImmediate = (envVsync && envVsync[0] == \'0\');\n'
            '    if (forceImmediate && modCi.presentMode != VK_PRESENT_MODE_IMMEDIATE_KHR) {\n'
            '      modCi.presentMode = VK_PRESENT_MODE_IMMEDIATE_KHR;\n'
            '      modifiedModeOrImgs = true;\n'
            '      useCi = &modCi;\n'
            '    }\n'
            '    if (modCi.minImageCount < 3u) {\n'
            '      modCi.minImageCount = 3u;\n'
            '      modifiedModeOrImgs = true;\n'
            '      useCi = &modCi;\n'
            '    }\n'
            '    const uint32_t cnt = g_swapchainCreateCount.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '    if (cnt <= 15u || (cnt % 100u) == 0u) {\n'
            '      std::fprintf(stderr, "[ios_swapchain] create #%u %ux%u (req=%ux%u, scale=%.2f/%.2f, mode=%d->%d, imgs=%u->%u)\\n",\n'
            '                   cnt, useCi->imageExtent.width, useCi->imageExtent.height,\n'
            '                   pCreateInfo->imageExtent.width, pCreateInfo->imageExtent.height,\n'
            '                   effScale, nativeScale,\n'
            '                   static_cast<int>(pCreateInfo->presentMode), static_cast<int>(useCi->presentMode),\n'
            '                   pCreateInfo->minImageCount, useCi->minImageCount);\n'
            '    }\n'
            '  }\n'
            '  VkResult r = fn(device, useCi, pAllocator, pSwapchain);\n'
            '  const VkSwapchainCreateInfoKHR* finalCi = useCi;\n'
            '  if (r != VK_SUCCESS && pCreateInfo && modifiedModeOrImgs) {\n'
            '    std::fprintf(stderr, "[ios_swapchain] IMMEDIATE/3buf rejected (r=%d), falling back to requested mode=%d imgs=%u\\n",\n'
            '                 static_cast<int>(r), static_cast<int>(pCreateInfo->presentMode), pCreateInfo->minImageCount);\n'
            '    modCi.presentMode = pCreateInfo->presentMode;\n'
            '    modCi.minImageCount = pCreateInfo->minImageCount;\n'
            '    finalCi = &modCi;\n'
            '    r = fn(device, finalCi, pAllocator, pSwapchain);\n'
            '  }\n'
            '  if (r != VK_SUCCESS && pCreateInfo && finalCi != pCreateInfo) {\n'
            '    std::fprintf(stderr, "[ios_swapchain] scaled extent rejected (r=%d), retrying untouched createInfo\\n", static_cast<int>(r));\n'
            '    finalCi = pCreateInfo;\n'
            '    r = fn(device, finalCi, pAllocator, pSwapchain);\n'
            '  }\n'
            '  if (r == VK_SUCCESS && finalCi) {\n'
            '    g_lastSwapchainW.store(finalCi->imageExtent.width, std::memory_order_release);\n'
            '    g_lastSwapchainH.store(finalCi->imageExtent.height, std::memory_order_release);\n'
            '  }\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '#endif\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkWaitForFences(\n'
            '    VkDevice device, uint32_t fenceCount, const VkFence* pFences,\n'
            '    VkBool32 waitAll, uint64_t timeout) {\n'
            '  auto fn = g_real_vkWaitForFences.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_DEVICE_LOST;\n'
            '  for (;;) {\n'
            '    naruto_ios_gpu_wait_if_paused();\n'
            '    const uint64_t ep = naruto_ios_gpu_pause_epoch();\n'
            '    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '    VkResult r = fn(device, fenceCount, pFences, waitAll, timeout);\n'
            '    if (timeout > 0) {\n'
            '      g_profWaitNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '    }\n'
            '    if (r == VK_TIMEOUT && (naruto_ios_gpu_is_paused() || naruto_ios_gpu_pause_epoch() != ep)) {\n'
            '      continue;\n'
            '    }\n'
            '    return r;\n'
            '  }\n'
            '}\n'
            '#if defined(VK_VERSION_1_2)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkWaitSemaphores(\n'
            '    VkDevice device, const VkSemaphoreWaitInfo* pWaitInfo, uint64_t timeout) {\n'
            '  auto fn = g_real_vkWaitSemaphores.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_DEVICE_LOST;\n'
            '  for (;;) {\n'
            '    naruto_ios_gpu_wait_if_paused();\n'
            '    const uint64_t ep = naruto_ios_gpu_pause_epoch();\n'
            '    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '    VkResult r = fn(device, pWaitInfo, timeout);\n'
            '    if (timeout > 0) {\n'
            '      g_profWaitNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '    }\n'
            '    if (r == VK_TIMEOUT && (naruto_ios_gpu_is_paused() || naruto_ios_gpu_pause_epoch() != ep)) {\n'
            '      continue;\n'
            '    }\n'
            '    return r;\n'
            '  }\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_KHR_timeline_semaphore)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkWaitSemaphoresKHR(\n'
            '    VkDevice device, const VkSemaphoreWaitInfoKHR* pWaitInfo, uint64_t timeout) {\n'
            '  auto fn = g_real_vkWaitSemaphoresKHR.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_DEVICE_LOST;\n'
            '  for (;;) {\n'
            '    naruto_ios_gpu_wait_if_paused();\n'
            '    const uint64_t ep = naruto_ios_gpu_pause_epoch();\n'
            '    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '    VkResult r = fn(device, pWaitInfo, timeout);\n'
            '    if (timeout > 0) {\n'
            '      g_profWaitNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);\n'
            '    }\n'
            '    if (r == VK_TIMEOUT && (naruto_ios_gpu_is_paused() || naruto_ios_gpu_pause_epoch() != ep)) {\n'
            '      continue;\n'
            '    }\n'
            '    return r;\n'
            '  }\n'
            '}\n'
            '#endif\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkGetFenceStatus(VkDevice device, VkFence fence) {\n'
            '  if (__builtin_expect(naruto_ios_gpu_is_paused(), 0)) naruto_ios_gpu_wait_if_paused();\n'
            '  auto fn = g_real_vkGetFenceStatus.load(std::memory_order_acquire);\n'
            '  return fn ? fn(device, fence) : VK_ERROR_DEVICE_LOST;\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueueWaitIdle(VkQueue queue) {\n'
            '  if (__builtin_expect(naruto_ios_gpu_is_paused(), 0)) naruto_ios_gpu_wait_if_paused();\n'
            '  auto fn = g_real_vkQueueWaitIdle.load(std::memory_order_acquire);\n'
            '  return fn ? fn(queue) : VK_ERROR_DEVICE_LOST;\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkCreateImage(\n'
            '    VkDevice device, const VkImageCreateInfo* pCreateInfo,\n'
            '    const VkAllocationCallbacks* pAllocator, VkImage* pImage) {\n'
            '  auto fn = g_real_vkCreateImage.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_DEVICE_LOST;\n'
            '  if (pCreateInfo) {\n'
            '    const uint32_t samples = static_cast<uint32_t>(pCreateInfo->samples);\n'
            '    if (samples > 1u) g_msaaImgTotal.fetch_add(1, std::memory_order_relaxed);\n'
            '    const bool isAttachment = (pCreateInfo->usage & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT)) != 0;\n'
            '    if (samples > 1u || (isAttachment && pCreateInfo->extent.width >= 256u)) {\n'
            '      const uint32_t n = g_msaaImgDiagLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '      if (n <= 24u) {\n'
            '        std::fprintf(stderr, "[ios_msaa] vkCreateImage #%u %ux%u fmt=%d samples=%ux usage=0x%x\\n",\n'
            '                     n, pCreateInfo->extent.width, pCreateInfo->extent.height,\n'
            '                     static_cast<int>(pCreateInfo->format), samples,\n'
            '                     static_cast<unsigned>(pCreateInfo->usage));\n'
            '      }\n'
            '    }\n'
            '  }\n'
            '  return fn(device, pCreateInfo, pAllocator, pImage);\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkCreateRenderPass(\n'
            '    VkDevice device, const VkRenderPassCreateInfo* pCreateInfo,\n'
            '    const VkAllocationCallbacks* pAllocator, VkRenderPass* pRenderPass) {\n'
            '  auto fn = g_real_vkCreateRenderPass.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_DEVICE_LOST;\n'
            '  const VkRenderPassCreateInfo* useCi = pCreateInfo;\n'
            '  VkRenderPassCreateInfo modCi;\n'
            '  std::vector<VkAttachmentDescription> modAtts;\n'
            '  uint32_t flags = 0;\n'
            '  uint32_t maxSamples = 1u;\n'
            '  if (pCreateInfo && pCreateInfo->attachmentCount > 0 && pCreateInfo->pAttachments) {\n'
            '    const bool dropDepth = naruto_ios_drop_depth_store();\n'
            '    if (dropDepth) {\n'
            '      modCi = *pCreateInfo;\n'
            '      modAtts.assign(pCreateInfo->pAttachments, pCreateInfo->pAttachments + pCreateInfo->attachmentCount);\n'
            '      for (auto& a : modAtts) {\n'
            '        if (naruto_ios_is_depth_format(a.format)) {\n'
            '          a.storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;\n'
            '          a.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;\n'
            '        }\n'
            '      }\n'
            '      modCi.pAttachments = modAtts.data();\n'
            '      useCi = &modCi;\n'
            '    }\n'
            '    for (uint32_t i = 0; i < useCi->attachmentCount; ++i) {\n'
            '      const auto& a = useCi->pAttachments[i];\n'
            '      const uint32_t s = static_cast<uint32_t>(a.samples);\n'
            '      if (s > maxSamples) maxSamples = s;\n'
            '      if (s > 1u) flags |= kRpFlagMsaa;\n'
            '      const bool isDepth = naruto_ios_is_depth_format(a.format);\n'
            '      if (isDepth) {\n'
            '        if (a.loadOp == VK_ATTACHMENT_LOAD_OP_LOAD) flags |= kRpFlagDLoad;\n'
            '        if (a.storeOp == VK_ATTACHMENT_STORE_OP_STORE) flags |= kRpFlagDStore;\n'
            '      } else {\n'
            '        if (a.loadOp == VK_ATTACHMENT_LOAD_OP_LOAD) flags |= kRpFlagCLoad;\n'
            '        else if (a.loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR) flags |= kRpFlagCClr;\n'
            '        else if (a.loadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE) flags |= kRpFlagCDC;\n'
            '        if (a.storeOp == VK_ATTACHMENT_STORE_OP_STORE) flags |= kRpFlagCStore;\n'
            '      }\n'
            '    }\n'
            '    if (useCi->pSubpasses) {\n'
            '      for (uint32_t i = 0; i < useCi->subpassCount; ++i) {\n'
            '        if (useCi->pSubpasses[i].pResolveAttachments != nullptr) flags |= kRpFlagResolve;\n'
            '      }\n'
            '    }\n'
            '  }\n'
            '  VkResult r = fn(device, useCi, pAllocator, pRenderPass);\n'
            '  if (r == VK_SUCCESS && pRenderPass && *pRenderPass != VK_NULL_HANDLE) {\n'
            '    naruto_ios_rp_cache_put(*pRenderPass, flags);\n'
            '    const uint32_t n = g_rpCreateLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '    if (n <= 24u && useCi) {\n'
            '      std::fprintf(stderr, "[ios_rp] create #%u atts=%u sub=%u maxSamples=%ux cL=%d cS=%d dL=%d dS=%d res=%d\\n",\n'
            '                   n, useCi->attachmentCount, useCi->subpassCount, maxSamples,\n'
            '                   (flags & kRpFlagCLoad) ? 1 : 0, (flags & kRpFlagCStore) ? 1 : 0,\n'
            '                   (flags & kRpFlagDLoad) ? 1 : 0, (flags & kRpFlagDStore) ? 1 : 0,\n'
            '                   (flags & kRpFlagResolve) ? 1 : 0);\n'
            '    }\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            '#if defined(VK_VERSION_1_2)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkCreateRenderPass2(\n'
            '    VkDevice device, const VkRenderPassCreateInfo2* pCreateInfo,\n'
            '    const VkAllocationCallbacks* pAllocator, VkRenderPass* pRenderPass) {\n'
            '  auto fn = g_real_vkCreateRenderPass2.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_DEVICE_LOST;\n'
            '  uint32_t flags = 0;\n'
            '  uint32_t maxSamples = 1u;\n'
            '  if (pCreateInfo && pCreateInfo->pAttachments) {\n'
            '    for (uint32_t i = 0; i < pCreateInfo->attachmentCount; ++i) {\n'
            '      const auto& a = pCreateInfo->pAttachments[i];\n'
            '      const uint32_t s = static_cast<uint32_t>(a.samples);\n'
            '      if (s > maxSamples) maxSamples = s;\n'
            '      if (s > 1u) flags |= kRpFlagMsaa;\n'
            '      const bool isDepth = naruto_ios_is_depth_format(a.format);\n'
            '      if (isDepth) {\n'
            '        if (a.loadOp == VK_ATTACHMENT_LOAD_OP_LOAD) flags |= kRpFlagDLoad;\n'
            '        if (a.storeOp == VK_ATTACHMENT_STORE_OP_STORE) flags |= kRpFlagDStore;\n'
            '      } else {\n'
            '        if (a.loadOp == VK_ATTACHMENT_LOAD_OP_LOAD) flags |= kRpFlagCLoad;\n'
            '        else if (a.loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR) flags |= kRpFlagCClr;\n'
            '        else if (a.loadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE) flags |= kRpFlagCDC;\n'
            '        if (a.storeOp == VK_ATTACHMENT_STORE_OP_STORE) flags |= kRpFlagCStore;\n'
            '      }\n'
            '    }\n'
            '    if (pCreateInfo->pSubpasses) {\n'
            '      for (uint32_t i = 0; i < pCreateInfo->subpassCount; ++i) {\n'
            '        if (pCreateInfo->pSubpasses[i].pResolveAttachments != nullptr) flags |= kRpFlagResolve;\n'
            '      }\n'
            '    }\n'
            '  }\n'
            '  VkResult r = fn(device, pCreateInfo, pAllocator, pRenderPass);\n'
            '  if (r == VK_SUCCESS && pRenderPass && *pRenderPass != VK_NULL_HANDLE) {\n'
            '    naruto_ios_rp_cache_put(*pRenderPass, flags);\n'
            '    const uint32_t n = g_rpCreateLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '    if (n <= 24u && pCreateInfo) {\n'
            '      std::fprintf(stderr, "[ios_rp] create2 #%u atts=%u sub=%u maxSamples=%ux cL=%d cS=%d dL=%d dS=%d res=%d\\n",\n'
            '                   n, pCreateInfo->attachmentCount, pCreateInfo->subpassCount, maxSamples,\n'
            '                   (flags & kRpFlagCLoad) ? 1 : 0, (flags & kRpFlagCStore) ? 1 : 0,\n'
            '                   (flags & kRpFlagDLoad) ? 1 : 0, (flags & kRpFlagDStore) ? 1 : 0,\n'
            '                   (flags & kRpFlagResolve) ? 1 : 0);\n'
            '    }\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdBeginRenderPass2(\n'
            '    VkCommandBuffer cmd, const VkRenderPassBeginInfo* pRenderPassBegin, const VkSubpassBeginInfo* pSubpassBeginInfo) {\n'
            '  ++g_tlsProf.rpasses;\n'
            '  if (pRenderPassBegin) naruto_ios_rp_cache_note_begin(pRenderPassBegin->renderPass);\n'
            '  auto fn = g_real_vkCmdBeginRenderPass2.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, pRenderPassBegin, pSubpassBeginInfo);\n'
            '}\n'
            '#endif\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkDestroyRenderPass(\n'
            '    VkDevice device, VkRenderPass renderPass, const VkAllocationCallbacks* pAllocator) {\n'
            '  naruto_ios_rp_cache_erase(renderPass);\n'
            '  auto fn = g_real_vkDestroyRenderPass.load(std::memory_order_acquire);\n'
            '  if (fn) fn(device, renderPass, pAllocator);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdBeginRenderPass(\n'
            '    VkCommandBuffer cmd, const VkRenderPassBeginInfo* pRenderPassBegin, VkSubpassContents contents) {\n'
            '  ++g_tlsProf.rpasses;\n'
            '  if (pRenderPassBegin) naruto_ios_rp_cache_note_begin(pRenderPassBegin->renderPass);\n'
            '  auto fn = g_real_vkCmdBeginRenderPass.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, pRenderPassBegin, contents);\n'
            '}\n'
            '#if defined(VK_VERSION_1_3) || defined(VK_KHR_dynamic_rendering)\n'
            'inline void naruto_ios_account_dynamic_rendering(const VkRenderingInfo* pInfo) {\n'
            '  ++g_tlsProf.rpasses;\n'
            '  ++g_tlsProf.dynRpasses;\n'
            '  if (!pInfo) return;\n'
            '  bool cL = false, cS = false, res = false;\n'
            '  for (uint32_t i = 0; i < pInfo->colorAttachmentCount; ++i) {\n'
            '    const auto& a = pInfo->pColorAttachments[i];\n'
            '    if (a.loadOp == VK_ATTACHMENT_LOAD_OP_LOAD) cL = true;\n'
            '    if (a.storeOp == VK_ATTACHMENT_STORE_OP_STORE) cS = true;\n'
            '    if (a.resolveMode != VK_RESOLVE_MODE_NONE && a.resolveImageView != VK_NULL_HANDLE) res = true;\n'
            '  }\n'
            '  if (cL) ++g_tlsProf.cLoad;\n'
            '  if (cS) ++g_tlsProf.cStore;\n'
            '  if (res) ++g_tlsProf.rpRes;\n'
            '  if (pInfo->pDepthAttachment) {\n'
            '    if (pInfo->pDepthAttachment->loadOp == VK_ATTACHMENT_LOAD_OP_LOAD) ++g_tlsProf.dLoad;\n'
            '    if (pInfo->pDepthAttachment->storeOp == VK_ATTACHMENT_STORE_OP_STORE) ++g_tlsProf.dStore;\n'
            '  }\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_3)\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdBeginRendering(VkCommandBuffer cmd, const VkRenderingInfo* pInfo) {\n'
            '  const VkRenderingInfo* useInfo = pInfo;\n'
            '  VkRenderingInfo modInfo;\n'
            '  VkRenderingAttachmentInfo modDepth, modStencil;\n'
            '  if (pInfo && naruto_ios_drop_depth_store() && (pInfo->pDepthAttachment || pInfo->pStencilAttachment)) {\n'
            '    modInfo = *pInfo;\n'
            '    if (pInfo->pDepthAttachment) {\n'
            '      modDepth = *pInfo->pDepthAttachment;\n'
            '      modDepth.storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;\n'
            '      modInfo.pDepthAttachment = &modDepth;\n'
            '    }\n'
            '    if (pInfo->pStencilAttachment) {\n'
            '      modStencil = *pInfo->pStencilAttachment;\n'
            '      modStencil.storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;\n'
            '      modInfo.pStencilAttachment = &modStencil;\n'
            '    }\n'
            '    useInfo = &modInfo;\n'
            '  }\n'
            '  naruto_ios_account_dynamic_rendering(useInfo);\n'
            '  auto fn = g_real_vkCmdBeginRendering.load(std::memory_order_acquire);\n'
            '  if (fn) fn(cmd, useInfo);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdPipelineBarrier2(VkCommandBuffer cmd, const VkDependencyInfo* pDep) {\n'
            '  ++g_tlsProf.barriers;\n'
            '  auto fn = g_real_vkCmdPipelineBarrier2.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, pDep);\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_KHR_dynamic_rendering)\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdBeginRenderingKHR(VkCommandBuffer cmd, const VkRenderingInfoKHR* pInfo) {\n'
            '  const VkRenderingInfoKHR* useInfo = pInfo;\n'
            '  VkRenderingInfoKHR modInfo;\n'
            '  VkRenderingAttachmentInfoKHR modDepth, modStencil;\n'
            '  if (pInfo && naruto_ios_drop_depth_store() && (pInfo->pDepthAttachment || pInfo->pStencilAttachment)) {\n'
            '    modInfo = *pInfo;\n'
            '    if (pInfo->pDepthAttachment) {\n'
            '      modDepth = *pInfo->pDepthAttachment;\n'
            '      modDepth.storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;\n'
            '      modInfo.pDepthAttachment = &modDepth;\n'
            '    }\n'
            '    if (pInfo->pStencilAttachment) {\n'
            '      modStencil = *pInfo->pStencilAttachment;\n'
            '      modStencil.storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;\n'
            '      modInfo.pStencilAttachment = &modStencil;\n'
            '    }\n'
            '    useInfo = &modInfo;\n'
            '  }\n'
            '  naruto_ios_account_dynamic_rendering(useInfo);\n'
            '  auto fn = g_real_vkCmdBeginRenderingKHR.load(std::memory_order_acquire);\n'
            '  if (fn) fn(cmd, useInfo);\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_KHR_synchronization2)\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdPipelineBarrier2KHR(VkCommandBuffer cmd, const VkDependencyInfoKHR* pDep) {\n'
            '  ++g_tlsProf.barriers;\n'
            '  auto fn = g_real_vkCmdPipelineBarrier2KHR.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, pDep);\n'
            '}\n'
            '#endif\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdDraw(\n'
            '    VkCommandBuffer cmd, uint32_t vc, uint32_t ic, uint32_t fv, uint32_t fi) {\n'
            '  ++g_tlsProf.draws;\n'
            '  auto fn = g_real_vkCmdDraw.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, vc, ic, fv, fi);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdDrawIndexed(\n'
            '    VkCommandBuffer cmd, uint32_t idxC, uint32_t instC, uint32_t fIdx, int32_t vOff, uint32_t fInst) {\n'
            '  ++g_tlsProf.draws;\n'
            '  auto fn = g_real_vkCmdDrawIndexed.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, idxC, instC, fIdx, vOff, fInst);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdDrawIndirect(\n'
            '    VkCommandBuffer cmd, VkBuffer buf, VkDeviceSize off, uint32_t dc, uint32_t stride) {\n'
            '  g_tlsProf.draws += (dc ? dc : 1u);\n'
            '  auto fn = g_real_vkCmdDrawIndirect.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, buf, off, dc, stride);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdDrawIndexedIndirect(\n'
            '    VkCommandBuffer cmd, VkBuffer buf, VkDeviceSize off, uint32_t dc, uint32_t stride) {\n'
            '  g_tlsProf.draws += (dc ? dc : 1u);\n'
            '  auto fn = g_real_vkCmdDrawIndexedIndirect.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, buf, off, dc, stride);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdDispatch(\n'
            '    VkCommandBuffer cmd, uint32_t gx, uint32_t gy, uint32_t gz) {\n'
            '  ++g_tlsProf.dispatches;\n'
            '  auto fn = g_real_vkCmdDispatch.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, gx, gy, gz);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdPipelineBarrier(\n'
            '    VkCommandBuffer cmd, VkPipelineStageFlags srcMask, VkPipelineStageFlags dstMask, VkDependencyFlags depFlags,\n'
            '    uint32_t memCount, const VkMemoryBarrier* pMem, uint32_t bufCount, const VkBufferMemoryBarrier* pBuf,\n'
            '    uint32_t imgCount, const VkImageMemoryBarrier* pImg) {\n'
            '  ++g_tlsProf.barriers;\n'
            '  auto fn = g_real_vkCmdPipelineBarrier.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, srcMask, dstMask, depFlags, memCount, pMem, bufCount, pBuf, imgCount, pImg);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdCopyImage(\n'
            '    VkCommandBuffer cmd, VkImage src, VkImageLayout srcL, VkImage dst, VkImageLayout dstL,\n'
            '    uint32_t regCount, const VkImageCopy* pRegs) {\n'
            '  ++g_tlsProf.copies;\n'
            '  auto fn = g_real_vkCmdCopyImage.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, src, srcL, dst, dstL, regCount, pRegs);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdCopyImageToBuffer(\n'
            '    VkCommandBuffer cmd, VkImage src, VkImageLayout srcL, VkBuffer dst,\n'
            '    uint32_t regCount, const VkBufferImageCopy* pRegs) {\n'
            '  ++g_tlsProf.readbacks;\n'
            '  auto fn = g_real_vkCmdCopyImageToBuffer.load(std::memory_order_acquire);\n'
            '  if (fn) fn(cmd, src, srcL, dst, regCount, pRegs);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdBlitImage(\n'
            '    VkCommandBuffer cmd, VkImage src, VkImageLayout srcL, VkImage dst, VkImageLayout dstL,\n'
            '    uint32_t regCount, const VkImageBlit* pRegs, VkFilter filter) {\n'
            '  ++g_tlsProf.blits;\n'
            '  auto fn = g_real_vkCmdBlitImage.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, src, srcL, dst, dstL, regCount, pRegs, filter);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdResolveImage(\n'
            '    VkCommandBuffer cmd, VkImage src, VkImageLayout srcL, VkImage dst, VkImageLayout dstL,\n'
            '    uint32_t regCount, const VkImageResolve* pRegs) {\n'
            '  ++g_tlsProf.resolves;\n'
            '  auto fn = g_real_vkCmdResolveImage.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, src, srcL, dst, dstL, regCount, pRegs);\n'
            '}\n'
            'VKAPI_ATTR void VKAPI_CALL naruto_ios_proxy_vkCmdCopyBuffer(\n'
            '    VkCommandBuffer cmd, VkBuffer src, VkBuffer dst, uint32_t regCount, const VkBufferCopy* pRegs) {\n'
            '  ++g_tlsProf.bufCopies;\n'
            '  auto fn = g_real_vkCmdCopyBuffer.load(std::memory_order_relaxed);\n'
            '  if (fn) fn(cmd, src, dst, regCount, pRegs);\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkCreateGraphicsPipelines(\n'
            '    VkDevice dev, VkPipelineCache cache, uint32_t createInfoCount,\n'
            '    const VkGraphicsPipelineCreateInfo* pCreateInfos, const VkAllocationCallbacks* pAlloc, VkPipeline* pPipes) {\n'
            '  g_profPsoNew.fetch_add(createInfoCount, std::memory_order_relaxed);\n'
            '  auto fn = g_real_vkCreateGraphicsPipelines.load(std::memory_order_acquire);\n'
            '  return fn ? fn(dev, cache, createInfoCount, pCreateInfos, pAlloc, pPipes) : VK_ERROR_DEVICE_LOST;\n'
            '}\n'
            'VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL naruto_ios_proxy_vkGetDeviceProcAddr(VkDevice device, const char* pName);\n'
            'VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL naruto_ios_proxy_vkGetInstanceProcAddr(VkInstance instance, const char* pName);\n'
            'PFN_vkVoidFunction naruto_ios_wrap_vk_proc(const char* pName, PFN_vkVoidFunction realFn) {\n'
            '  if (!pName || !realFn) return realFn;\n'
            '  if (std::strcmp(pName, "vkGetInstanceProcAddr") == 0) {\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkGetInstanceProcAddr);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkGetDeviceProcAddr") == 0) {\n'
            '    g_real_vkGetDeviceProcAddr.store(reinterpret_cast<PFN_vkGetDeviceProcAddr>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkGetDeviceProcAddr);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkCreateDevice") == 0) {\n'
            '    g_real_vkCreateDevice.store(reinterpret_cast<PFN_vkCreateDevice>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCreateDevice);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkDestroyDevice") == 0) {\n'
            '    g_real_vkDestroyDevice.store(reinterpret_cast<PFN_vkDestroyDevice>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkDestroyDevice);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkDeviceWaitIdle") == 0) {\n'
            '    g_real_vkDeviceWaitIdle.store(reinterpret_cast<PFN_vkDeviceWaitIdle>(realFn), std::memory_order_release);\n'
            '    return realFn;\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkQueueWaitIdle") == 0) {\n'
            '    g_real_vkQueueWaitIdle.store(reinterpret_cast<PFN_vkQueueWaitIdle>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkQueueWaitIdle);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkQueueSubmit") == 0) {\n'
            '    g_real_vkQueueSubmit.store(reinterpret_cast<PFN_vkQueueSubmit>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkQueueSubmit);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkWaitForFences") == 0) {\n'
            '    g_real_vkWaitForFences.store(reinterpret_cast<PFN_vkWaitForFences>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkWaitForFences);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkGetFenceStatus") == 0) {\n'
            '    g_real_vkGetFenceStatus.store(reinterpret_cast<PFN_vkGetFenceStatus>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkGetFenceStatus);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkCreateImage") == 0) {\n'
            '    g_real_vkCreateImage.store(reinterpret_cast<PFN_vkCreateImage>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCreateImage);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkCreateRenderPass") == 0) {\n'
            '    g_real_vkCreateRenderPass.store(reinterpret_cast<PFN_vkCreateRenderPass>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCreateRenderPass);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkDestroyRenderPass") == 0) {\n'
            '    g_real_vkDestroyRenderPass.store(reinterpret_cast<PFN_vkDestroyRenderPass>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkDestroyRenderPass);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdBeginRenderPass") == 0) {\n'
            '    g_real_vkCmdBeginRenderPass.store(reinterpret_cast<PFN_vkCmdBeginRenderPass>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdBeginRenderPass);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdDraw") == 0) {\n'
            '    g_real_vkCmdDraw.store(reinterpret_cast<PFN_vkCmdDraw>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdDraw);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdDrawIndexed") == 0) {\n'
            '    g_real_vkCmdDrawIndexed.store(reinterpret_cast<PFN_vkCmdDrawIndexed>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdDrawIndexed);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdDrawIndirect") == 0) {\n'
            '    g_real_vkCmdDrawIndirect.store(reinterpret_cast<PFN_vkCmdDrawIndirect>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdDrawIndirect);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdDrawIndexedIndirect") == 0) {\n'
            '    g_real_vkCmdDrawIndexedIndirect.store(reinterpret_cast<PFN_vkCmdDrawIndexedIndirect>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdDrawIndexedIndirect);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdDispatch") == 0) {\n'
            '    g_real_vkCmdDispatch.store(reinterpret_cast<PFN_vkCmdDispatch>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdDispatch);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdPipelineBarrier") == 0) {\n'
            '    g_real_vkCmdPipelineBarrier.store(reinterpret_cast<PFN_vkCmdPipelineBarrier>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdPipelineBarrier);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdCopyImage") == 0) {\n'
            '    g_real_vkCmdCopyImage.store(reinterpret_cast<PFN_vkCmdCopyImage>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdCopyImage);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdCopyImageToBuffer") == 0) {\n'
            '    g_real_vkCmdCopyImageToBuffer.store(reinterpret_cast<PFN_vkCmdCopyImageToBuffer>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdCopyImageToBuffer);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdBlitImage") == 0) {\n'
            '    g_real_vkCmdBlitImage.store(reinterpret_cast<PFN_vkCmdBlitImage>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdBlitImage);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdResolveImage") == 0) {\n'
            '    g_real_vkCmdResolveImage.store(reinterpret_cast<PFN_vkCmdResolveImage>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdResolveImage);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdCopyBuffer") == 0) {\n'
            '    g_real_vkCmdCopyBuffer.store(reinterpret_cast<PFN_vkCmdCopyBuffer>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdCopyBuffer);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkCreateGraphicsPipelines") == 0) {\n'
            '    g_real_vkCreateGraphicsPipelines.store(reinterpret_cast<PFN_vkCreateGraphicsPipelines>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCreateGraphicsPipelines);\n'
            '  }\n'
            '#if defined(VK_KHR_swapchain)\n'
            '  if (std::strcmp(pName, "vkQueuePresentKHR") == 0) {\n'
            '    g_real_vkQueuePresentKHR.store(reinterpret_cast<PFN_vkQueuePresentKHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkQueuePresentKHR);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkAcquireNextImageKHR") == 0) {\n'
            '    g_real_vkAcquireNextImageKHR.store(reinterpret_cast<PFN_vkAcquireNextImageKHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkAcquireNextImageKHR);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkCreateSwapchainKHR") == 0) {\n'
            '    g_real_vkCreateSwapchainKHR.store(reinterpret_cast<PFN_vkCreateSwapchainKHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCreateSwapchainKHR);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_2)\n'
            '  if (std::strcmp(pName, "vkWaitSemaphores") == 0) {\n'
            '    g_real_vkWaitSemaphores.store(reinterpret_cast<PFN_vkWaitSemaphores>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkWaitSemaphores);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkCreateRenderPass2") == 0) {\n'
            '    g_real_vkCreateRenderPass2.store(reinterpret_cast<PFN_vkCreateRenderPass2>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCreateRenderPass2);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdBeginRenderPass2") == 0) {\n'
            '    g_real_vkCmdBeginRenderPass2.store(reinterpret_cast<PFN_vkCmdBeginRenderPass2>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdBeginRenderPass2);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_KHR_timeline_semaphore)\n'
            '  if (std::strcmp(pName, "vkWaitSemaphoresKHR") == 0) {\n'
            '    g_real_vkWaitSemaphoresKHR.store(reinterpret_cast<PFN_vkWaitSemaphoresKHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkWaitSemaphoresKHR);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_3)\n'
            '  if (std::strcmp(pName, "vkQueueSubmit2") == 0) {\n'
            '    g_real_vkQueueSubmit2.store(reinterpret_cast<PFN_vkQueueSubmit2>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkQueueSubmit2);\n'
            '  }\n'
            '  if (std::strcmp(pName, "vkCmdBeginRendering") == 0) {\n'
            '    g_real_vkCmdBeginRendering.store(reinterpret_cast<PFN_vkCmdBeginRendering>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdBeginRendering);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdPipelineBarrier2") == 0) {\n'
            '    g_real_vkCmdPipelineBarrier2.store(reinterpret_cast<PFN_vkCmdPipelineBarrier2>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdPipelineBarrier2);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_KHR_synchronization2)\n'
            '  if (std::strcmp(pName, "vkQueueSubmit2KHR") == 0) {\n'
            '    g_real_vkQueueSubmit2KHR.store(reinterpret_cast<PFN_vkQueueSubmit2KHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkQueueSubmit2KHR);\n'
            '  }\n'
            '  if (naruto_ios_vk_prof_enabled() && std::strcmp(pName, "vkCmdPipelineBarrier2KHR") == 0) {\n'
            '    g_real_vkCmdPipelineBarrier2KHR.store(reinterpret_cast<PFN_vkCmdPipelineBarrier2KHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdPipelineBarrier2KHR);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_KHR_dynamic_rendering)\n'
            '  if (std::strcmp(pName, "vkCmdBeginRenderingKHR") == 0) {\n'
            '    g_real_vkCmdBeginRenderingKHR.store(reinterpret_cast<PFN_vkCmdBeginRenderingKHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCmdBeginRenderingKHR);\n'
            '  }\n'
            '#endif\n'
            '  return realFn;\n'
            '}\n'
            'VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL naruto_ios_proxy_vkGetDeviceProcAddr(VkDevice device, const char* pName) {\n'
            '  auto gdpa = g_real_vkGetDeviceProcAddr.load(std::memory_order_acquire);\n'
            '  if (!gdpa) return nullptr;\n'
            '  return naruto_ios_wrap_vk_proc(pName, gdpa(device, pName));\n'
            '}\n'
            'VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL naruto_ios_proxy_vkGetInstanceProcAddr(VkInstance instance, const char* pName) {\n'
            '  auto gipa = g_real_vkGetInstanceProcAddr.load(std::memory_order_acquire);\n'
            '  if (!gipa) return nullptr;\n'
            '  if (instance != VK_NULL_HANDLE && !g_real_vkGetDeviceProcAddr.load(std::memory_order_acquire)) {\n'
            '    auto gdpa = reinterpret_cast<PFN_vkGetDeviceProcAddr>(gipa(instance, "vkGetDeviceProcAddr"));\n'
            '    if (gdpa) g_real_vkGetDeviceProcAddr.store(gdpa, std::memory_order_release);\n'
            '  }\n'
            '  return naruto_ios_wrap_vk_proc(pName, gipa(instance, pName));\n'
            '}\n'
            '}  // namespace\n'
            'extern "C" __attribute__((visibility("default"), used)) void* naruto_ios_install_vk_proxy_raw(void* real_gipa_void) {\n'
            '  if (!real_gipa_void) return nullptr;\n'
            '  void* proxyPtr = reinterpret_cast<void*>(&naruto_ios_proxy_vkGetInstanceProcAddr);\n'
            '  if (real_gipa_void == proxyPtr) return proxyPtr;\n'
            '  auto realFn = reinterpret_cast<PFN_vkGetInstanceProcAddr>(real_gipa_void);\n'
            '  PFN_vkGetInstanceProcAddr prev = g_real_vkGetInstanceProcAddr.exchange(realFn, std::memory_order_acq_rel);\n'
            '  naruto_ios_gpu_register_idle_fn(&naruto_ios_vk_wait_all_idle, nullptr);\n'
            '  if (!prev) {\n'
            '    std::fprintf(stderr, "[ios_lifecycle] Installed global Vulkan proc proxy + frame profiler over %p\\n", real_gipa_void);\n'
            '  }\n'
            '  return proxyPtr;\n'
            '}\n'
            '#endif\n\n'
        )
        return text[:m.start()] + bridge + text[m.start():]

    patch_file(target, transform, tag='PLUME_LIFECYCLE_AND_FPS_V18', quiet_miss=True)


def patch_app_vulkan_proxy(pc: Path):
    """Also route any direct dlsym(..., vkGetInstanceProcAddr) or SDL_Vulkan_GetVkGetInstanceProcAddr in app/src through our proxy."""
    dlsym_re = re.compile(r'\bdlsym\s*\(([^()]+,\s*"vkGetInstanceProcAddr"\s*)\)')
    sdl_gipa_re = re.compile(r'\bSDL_Vulkan_GetVkGetInstanceProcAddr\s*\(\s*\)')
    decl = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#if TARGET_OS_IPHONE\n'
        '#ifdef __cplusplus\n'
        'extern "C" void* naruto_ios_install_vk_proxy_raw(void* real_gipa);\n'
        '#else\n'
        'extern void* naruto_ios_install_vk_proxy_raw(void* real_gipa);\n'
        '#endif\n'
        '#else\n'
        '#define naruto_ios_install_vk_proxy_raw(x) (x)\n'
        '#endif\n'
        '#endif\n'
    )
    for target in iter_source_files(pc / 'app/src'):
        if target.suffix.lower() not in ('.c', '.cc', '.cpp', '.cxx', '.mm'):
            continue
        raw = target.read_text(errors='replace')
        has_dlsym = bool(dlsym_re.search(raw))
        has_sdl = bool(sdl_gipa_re.search(raw))
        if not (has_dlsym or has_sdl):
            continue

        def transform(text: str) -> str:
            updated = text
            any_changed = False
            if has_dlsym:
                updated, ch = _replace_code_lines(
                    updated, dlsym_re,
                    lambda m: f'naruto_ios_install_vk_proxy_raw(dlsym({m.group(1)}))'
                )
                if ch:
                    any_changed = True
            if has_sdl:
                updated, ch = _replace_code_lines(
                    updated, sdl_gipa_re,
                    lambda _: '((SDL_FunctionPointer)naruto_ios_install_vk_proxy_raw((void*)SDL_Vulkan_GetVkGetInstanceProcAddr()))'
                )
                if ch:
                    any_changed = True
            return (decl + updated) if any_changed else text

        patch_file(target, transform, tag='APP_VK_PROXY_V1', quiet_miss=True)


def hook_ios_perf_hud(root: Path, pc: Path):
    src = root / 'ios_perf_hud.mm'
    if not src.is_file():
        print('[PATCH][WARN] ios_perf_hud.mm не найден, пропускаю', flush=True)
        return
    dst = pc / 'app/src/ios_perf_hud.mm'
    shutil.copy2(src, dst)

    cmakelists = pc / 'app/CMakeLists.txt'

    def transform(text: str) -> str:
        if 'src/ios_perf_hud.mm' in text:
            return text
        return (
            text + '\n'
            'if(IOS)\n'
            '    target_sources(narutorise PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src/ios_perf_hud.mm")\n'
            '    set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/src/ios_perf_hud.mm" PROPERTIES COMPILE_OPTIONS "-fobjc-arc")\n'
            '    target_link_libraries(narutorise PRIVATE "-framework UIKit" "-framework QuartzCore" "-framework Foundation")\n'
            'endif()\n'
        )

    patch_file(cmakelists, transform, tag='IOS_PERF_HUD_V1', is_cmake=True)


def patch_ios_sdl_audio_hook(pc: Path, sdk: Path):
    """Tracks every SDL3 logical audio device opened in SDK/app via dlsym so backgrounding silences audio immediately."""
    open_dev_re = re.compile(r'(?<![\w.>:])SDL_OpenAudioDevice\s*\(')
    open_stream_re = re.compile(r'(?<![\w.>:])SDL_OpenAudioDeviceStream\s*\(')
    close_dev_re = re.compile(r'(?<![\w.>:])SDL_CloseAudioDevice\s*\(')

    audio_shim = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#if TARGET_OS_IPHONE\n'
        '#include <SDL3/SDL_audio.h>\n'
        '#include <dlfcn.h>\n'
        '#include <cstdint>\n'
        'static inline void naruto_ios_pre_audio_open() {\n'
        '  using PrepFn = void (*)(void);\n'
        '  static PrepFn fn = reinterpret_cast<PrepFn>(dlsym(RTLD_DEFAULT, "naruto_ios_prepare_audio_session"));\n'
        '  if (fn) fn();\n'
        '}\n'
        'static inline SDL_AudioDeviceID naruto_ios_open_audio_dev(\n'
        '    SDL_AudioDeviceID devid, const SDL_AudioSpec* spec) {\n'
        '  naruto_ios_pre_audio_open();\n'
        '  SDL_AudioDeviceID opened = SDL_OpenAudioDevice(devid, spec);\n'
        '  if (opened != 0) {\n'
        '    using RegFn = void (*)(uint32_t);\n'
        '    static RegFn fn = reinterpret_cast<RegFn>(dlsym(RTLD_DEFAULT, "naruto_ios_register_sdl_audio_dev"));\n'
        '    if (fn) fn(static_cast<uint32_t>(opened));\n'
        '  }\n'
        '  return opened;\n'
        '}\n'
        'static inline SDL_AudioStream* naruto_ios_open_audio_stream(\n'
        '    SDL_AudioDeviceID devid, const SDL_AudioSpec* spec,\n'
        '    SDL_AudioStreamCallback callback, void* userdata) {\n'
        '  naruto_ios_pre_audio_open();\n'
        '  SDL_AudioStream* stream = SDL_OpenAudioDeviceStream(devid, spec, callback, userdata);\n'
        '  if (stream) {\n'
        '    SDL_AudioDeviceID opened = SDL_GetAudioStreamDevice(stream);\n'
        '    if (opened != 0) {\n'
        '      using RegFn = void (*)(uint32_t);\n'
        '      static RegFn fn = reinterpret_cast<RegFn>(dlsym(RTLD_DEFAULT, "naruto_ios_register_sdl_audio_dev"));\n'
        '      if (fn) fn(static_cast<uint32_t>(opened));\n'
        '    }\n'
        '  }\n'
        '  return stream;\n'
        '}\n'
        'static inline void naruto_ios_close_audio_dev(SDL_AudioDeviceID devid) {\n'
        '  if (devid != 0) {\n'
        '    using UnregFn = void (*)(uint32_t);\n'
        '    static UnregFn fn = reinterpret_cast<UnregFn>(dlsym(RTLD_DEFAULT, "naruto_ios_unregister_sdl_audio_dev"));\n'
        '    if (fn) fn(static_cast<uint32_t>(devid));\n'
        '  }\n'
        '  SDL_CloseAudioDevice(devid);\n'
        '}\n'
        '#endif\n'
        '#endif\n'
    )

    for base in (sdk / 'src', pc / 'app/src'):
        for p in iter_source_files(base):
            if p.suffix.lower() not in ('.cpp', '.cc', '.cxx', '.mm'):
                continue
            if p.name in ('ios_vpad.mm', 'ios_perf_hud.mm'):
                continue
            raw = p.read_text(errors='replace')
            has_open = bool(open_dev_re.search(raw))
            has_stream = bool(open_stream_re.search(raw))
            has_close = bool(close_dev_re.search(raw))
            if not (has_open or has_stream or has_close):
                continue

            def transform(text: str) -> str:
                updated = text
                any_changed = False
                if has_open:
                    updated, ch = _replace_code_lines(updated, open_dev_re, lambda _: 'naruto_ios_open_audio_dev(')
                    any_changed = any_changed or ch
                if has_stream:
                    updated, ch = _replace_code_lines(updated, open_stream_re, lambda _: 'naruto_ios_open_audio_stream(')
                    any_changed = any_changed or ch
                if has_close:
                    updated, ch = _replace_code_lines(updated, close_dev_re, lambda _: 'naruto_ios_close_audio_dev(')
                    any_changed = any_changed or ch
                if not any_changed:
                    return text
                return (
                    audio_shim
                    + '#if !(defined(__APPLE__) && TARGET_OS_IPHONE)\n'
                    + '#define naruto_ios_open_audio_dev SDL_OpenAudioDevice\n'
                    + '#define naruto_ios_open_audio_stream SDL_OpenAudioDeviceStream\n'
                    + '#define naruto_ios_close_audio_dev SDL_CloseAudioDevice\n'
                    + '#endif\n'
                    + updated
                )

            patch_file(p, transform, tag='IOS_SDL_AUDIO_LIFECYCLE_V2', quiet_miss=True)


def patch_sdk_thread_qos(pc: Path, sdk: Path):
    """Fixed A19 QoS scheduler (v12.3): keeps render, guest CPU, audio & worker threads on P-cores
    (QOS_CLASS_USER_INTERACTIVE), and ONLY offloads truly background shader/cache/log/vfs threads
    to E-cores (QOS_CLASS_UTILITY). Fixes the v12.2 substring bug where 'io' matched 'Presentation'/'Emulation'."""
    qos_re = re.compile(r'\bQOS_CLASS_DEFAULT\b')
    pthread_create_re = re.compile(r'(?<![\w.>:])(?:::)?pthread_create\s*\(')
    pthread_setname_re = re.compile(r'(?<![\w.>:])(?:::)?pthread_setname_np\s*\(')

    pthread_create_shim = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#if TARGET_OS_IPHONE\n'
        '#include <pthread.h>\n'
        'struct NarutoIOSPthreadTramp {\n'
        '  void* (*fn)(void*);\n'
        '  void* arg;\n'
        '};\n'
        'static void* naruto_ios_pthread_entry(void* raw) {\n'
        '  auto* t = static_cast<NarutoIOSPthreadTramp*>(raw);\n'
        '  auto fn = t->fn;\n'
        '  void* arg = t->arg;\n'
        '  delete t;\n'
        '  pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);\n'
        '#if defined(__aarch64__) && !defined(NARUTO_IOS_PERM_FZ_OFF)\n'
        '  {\n'
        '    unsigned long long _fpcr = 0;\n'
        '    __asm__ __volatile__("mrs %0, fpcr" : "=r"(_fpcr));\n'
        '    _fpcr |= (1ULL << 24) | (1ULL << 25) | (1ULL << 19);\n'
        '    __asm__ __volatile__("msr fpcr, %0" : : "r"(_fpcr));\n'
        '  }\n'
        '#endif\n'
        '  return fn(arg);\n'
        '}\n'
        'static inline int naruto_ios_pthread_create(\n'
        '    pthread_t* thread, const pthread_attr_t* attr,\n'
        '    void* (*start_routine)(void*), void* arg) {\n'
        '  auto* t = new NarutoIOSPthreadTramp{start_routine, arg};\n'
        '  int rc = pthread_create(thread, attr, &naruto_ios_pthread_entry, t);\n'
        '  if (rc != 0) delete t;\n'
        '  return rc;\n'
        '}\n'
        '#else\n'
        '#define naruto_ios_pthread_create pthread_create\n'
        '#endif\n'
        '#else\n'
        '#define naruto_ios_pthread_create pthread_create\n'
        '#endif\n'
    )

    pthread_setname_shim = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#if TARGET_OS_IPHONE\n'
        '#include <pthread.h>\n'
        '#include <cstring>\n'
        'static inline bool naruto_ios_is_render_thread_name(const char* name) {\n'
        '  if (!name) return false;\n'
        '  return std::strstr(name, "Engine") || std::strstr(name, "Translat") ||\n'
        '         std::strstr(name, "gpu")    || std::strstr(name, "GPU")    ||\n'
        '         std::strstr(name, "render") || std::strstr(name, "Render") ||\n'
        '         std::strstr(name, "present")|| std::strstr(name, "Present")||\n'
        '         std::strstr(name, "vulkan") || std::strstr(name, "Vulkan") ||\n'
        '         std::strstr(name, "plume")  || std::strstr(name, "Plume")  ||\n'
        '         std::strstr(name, "Audio")  || std::strstr(name, "audio")  ||\n'
        '         std::strstr(name, "APU")    || std::strstr(name, "apu")    ||\n'
        '         std::strstr(name, "XMA")    || std::strstr(name, "xma")    ||\n'
        '         std::strstr(name, "Sound")  || std::strstr(name, "sound")  ||\n'
        '         std::strstr(name, "Mixer")  || std::strstr(name, "mixer")  ||\n'
        '         std::strstr(name, "Voice")  || std::strstr(name, "voice")  ||\n'
        '         std::strstr(name, "Stream") || std::strstr(name, "stream") ||\n'
        '         std::strstr(name, "XAudio") || std::strstr(name, "xaudio") ||\n'
        '         std::strstr(name, "Decode") || std::strstr(name, "decode") ||\n'
        '         std::strstr(name, "Media")  || std::strstr(name, "media")  ||\n'
        '         std::strstr(name, "SDL")    || std::strstr(name, "Music")  || std::strstr(name, "BGM");\n'
        '}\n'
        'static inline bool naruto_ios_is_pipeline_thread_name(const char* name) {\n'
        '  if (!name) return false;\n'
        '  return std::strstr(name, "Pipeline") || std::strstr(name, "pipeline") ||\n'
        '         std::strstr(name, "Shader")   || std::strstr(name, "shader");\n'
        '}\n'
        'static inline bool naruto_ios_is_bg_thread_name(const char* name) {\n'
        '  if (!name) return false;\n'
        '  return std::strstr(name, "Logger") || std::strstr(name, "Log") ||\n'
        '         std::strstr(name, "Cache")  || std::strstr(name, "Saver") ||\n'
        '         std::strstr(name, "Sentry") || std::strstr(name, "sentry");\n'
        '}\n'
        'static inline int naruto_ios_pthread_setname_np(const char* name) {\n'
        '  if (naruto_ios_is_pipeline_thread_name(name)) {\n'
        '    pthread_set_qos_class_self_np(QOS_CLASS_DEFAULT, 0);\n'
        '  } else if (naruto_ios_is_render_thread_name(name)) {\n'
        '    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);\n'
        '  } else if (naruto_ios_is_bg_thread_name(name)) {\n'
        '    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);\n'
        '  } else {\n'
        '    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);\n'
        '  }\n'
        '  return pthread_setname_np(name);\n'
        '}\n'
        '#else\n'
        '#define naruto_ios_pthread_setname_np pthread_setname_np\n'
        '#endif\n'
        '#else\n'
        '#define naruto_ios_pthread_setname_np pthread_setname_np\n'
        '#endif\n'
    )

    _ = qos_re
    for base in (sdk / 'src', pc / 'app/src'):
        for p in iter_source_files(base):
            if p.suffix.lower() not in ('.cpp', '.cc', '.cxx', '.mm'):
                continue
            if p.name in ('ios_vpad.mm', 'ios_perf_hud.mm', 'plume_apple.mm'):
                continue
            raw = p.read_text(errors='replace')

            has_pc = bool(pthread_create_re.search(raw))
            has_sn = bool(pthread_setname_re.search(raw))
            if has_pc or has_sn:
                def transform_pthreads(t: str) -> str:
                    hdrs = []
                    updated = t
                    any_ch = False
                    if has_pc and 'naruto_ios_pthread_create' not in updated:
                        updated, ch = _replace_code_lines(
                            updated, pthread_create_re, lambda _: 'naruto_ios_pthread_create('
                        )
                        if ch:
                            hdrs.append(pthread_create_shim)
                            any_ch = True
                    if has_sn and 'naruto_ios_pthread_setname_np' not in updated:
                        updated, ch = _replace_code_lines(
                            updated, pthread_setname_re, lambda _: 'naruto_ios_pthread_setname_np('
                        )
                        if ch:
                            hdrs.append(pthread_setname_shim)
                            any_ch = True
                    return (''.join(hdrs) + updated) if any_ch else t

                patch_file(p, transform_pthreads, tag='IOS_PTHREAD_QOS_BOOST_V9', quiet_miss=True)


def patch_sdk_perf_counters_stub(pc: Path, sdk: Path) -> bool:
    """Safely stubs rex::perf::* getters referenced by app/src when REXGLUE_ENABLE_PERF_COUNTERS=OFF."""
    perf_call_re = re.compile(r'\brex::perf::([A-Za-z_]\w*)\s*\(')
    referenced: set[str] = set()
    for p in iter_source_files(pc / 'app/src'):
        txt = p.read_text(errors='replace')
        for m in perf_call_re.finditer(txt):
            referenced.add(m.group(1))
    if not referenced:
        referenced.add('GetSnapshotCounter')
    print(f'[PATCH][PERF] Referenced rex::perf functions in app/src: {sorted(referenced)}', flush=True)

    header_roots = [sdk / 'include', sdk / 'src']
    headers: list[Path] = []
    for root in header_roots:
        if not root.is_dir():
            continue
        for p in root.rglob('*'):
            if not p.is_file() or p.suffix.lower() not in ('.h', '.hh', '.hpp'):
                continue
            if any(part in ('thirdparty', 'third_party', '.git') for part in p.parts):
                continue
            txt = p.read_text(errors='replace')
            if any(fn in txt for fn in referenced):
                headers.append(p)

    stubbed: set[str] = set()
    for hp in headers:
        raw = hp.read_text(errors='replace')
        if 'NARUTO_IOS_A19_PERF_STUB_V1' in raw:
            for fn in referenced:
                if 'NARUTO_IOS_PERF_STUB' in raw and fn in raw:
                    stubbed.add(fn)
            continue

        new_text = raw
        file_changed = False
        for fn in sorted(referenced):
            if fn in stubbed:
                continue
            decl_re = re.compile(
                rf'^([ \t]*)((?:[\w:*&<>\[\], ]+?)\b{re.escape(fn)}\s*\([^;{{}}]*\)(?:\s*noexcept)?)\s*;([ \t]*)$',
                re.MULTILINE,
            )
            m = decl_re.search(new_text)
            if not m:
                inl_re = re.compile(rf'\binline\b[^;\n]*\b{re.escape(fn)}\s*\(')
                if inl_re.search(new_text):
                    stubbed.add(fn)
                continue
            indent, sig, trail = m.group(1), m.group(2).strip(), m.group(3)
            ret_part = sig.split(fn, 1)[0].strip()
            if ret_part.endswith('&') or 'operator' in ret_part:
                print(f'[PATCH][PERF][SKIP] Ref/operator signature for {fn}: {sig}', flush=True)
                continue
            clean_sig = re.sub(r'\bextern\b\s*', '', sig)
            clean_sig = re.sub(r'\bREX_[A-Z0-9_]*EXPORT[A-Z0-9_]*\b\s*', '', clean_sig)
            if not re.search(r'\binline\b', clean_sig):
                clean_sig = 'inline ' + clean_sig
            is_void = bool(re.match(r'^(?:inline\s+)?(?:\[\[[^\]]+\]\]\s*)?void\s+' + re.escape(fn) + r'\b', clean_sig))
            body = '{}' if is_void else '{ return {}; }'
            repl = (
                f'#if defined(NARUTO_IOS_PERF_STUB)\n'
                f'{indent}{clean_sig} {body}\n'
                f'#else\n'
                f'{indent}{sig};{trail}\n'
                f'#endif'
            )
            new_text = new_text[:m.start()] + repl + new_text[m.end():]
            stubbed.add(fn)
            file_changed = True
            print(f'[PATCH][PERF][OK] Stubbed rex::perf::{fn} in {hp.name}', flush=True)

        if file_changed:
            marker = make_marker('PERF_STUB_V1', is_cmake=False)
            hp.write_text(f'{marker}\n{new_text}')

    if stubbed == referenced:
        for p in iter_source_files(sdk / 'src'):
            if p.suffix.lower() not in ('.cpp', '.cc', '.cxx'):
                continue
            raw = p.read_text(errors='replace')
            if any(re.search(rf'\b{re.escape(fn)}\s*\(', raw) for fn in stubbed):
                if 'NARUTO_IOS_PERF_STUB' not in raw and any(
                    re.search(rf'\b{re.escape(fn)}\s*\([^;]*\)\s*\{{', raw) for fn in stubbed
                ):
                    def wrap_cpp(t: str) -> str:
                        return '#if !defined(NARUTO_IOS_PERF_STUB)\n' + t + '\n#endif\n'

                    patch_file(p, wrap_cpp, tag='PERF_STUB_CPP_GUARD_V1', quiet_miss=True)
        print(f'[PATCH][PERF] All {len(stubbed)} rex::perf symbol(s) safely stubbed -> REXGLUE_ENABLE_PERF_COUNTERS=OFF enabled!', flush=True)
        return True

    missing = sorted(referenced - stubbed)
    print(f'[PATCH][PERF][FALLBACK] Could not stub {missing} -> keeping REXGLUE_ENABLE_PERF_COUNTERS=ON', flush=True)
    return False




def patch_ios_pacing_and_completion_qos(pc: Path, sdk: Path):
    """Leaves MSAA completely stock (default 4x, switchable to 2x in-game),
    removes SwapLimiter CPU spinlock on iOS, and boosts Vulkan completion thread QoS."""
    _ = sdk

    # 1. Tighten SwapLimiter spin window from 1000us to 250us on iOS (75% less P-core burn, no timer overshoot)
    frame_cpp = pc / 'app/src/gpu/d3d/frame.cpp'

    def trim_swap_spin(text: str) -> str:
        text = re.sub(r'^/\* NARUTO_IOS_A19_IOS_NO_SWAP_SPIN_V\d+ \*/\n', '', text)
        old_block = (
            '    const int64_t remaining = l.next - now, margin = l.frequency / 1000;\n'
            '    if (remaining > margin && !platform::Sleep(remaining - margin)) ++l.timer_failures;\n'
            '    do {\n'
            '      platform::Pause();\n'
            '      now = platform::Ticks();\n'
            '    } while (now < l.next);'
        )
        if old_block not in text:
            raise RuntimeError(f'[PATCH][FATAL] Anchor miss in {frame_cpp.name} (PaceSwap spin block)')
        hdr = '' if 'TargetConditionals.h' in text else (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#endif\n'
        )
        new_block = (
            '    const int64_t remaining = l.next - now;\n'
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '    const int64_t margin = l.frequency / 4000;  // 250us tight spin\n'
            '#else\n'
            '    const int64_t margin = l.frequency / 1000;\n'
            '#endif\n'
            '    if (remaining > margin && !platform::Sleep(remaining - margin)) ++l.timer_failures;\n'
            '    now = platform::Ticks();\n'
            '    while (now < l.next) {\n'
            '      platform::Pause();\n'
            '      now = platform::Ticks();\n'
            '    }'
        )
        return hdr + text.replace(old_block, new_block, 1)

    patch_file(frame_cpp, trim_swap_spin, tag='IOS_NO_SWAP_SPIN_V5', quiet_miss=False)

    # 2. Boost Vulkan completion thread QoS on iOS
    comp_cpp = pc / 'app/src/gpu/backend/vulkan/completion.cpp'

    def boost_completion_qos(text: str) -> str:
        needle = 'rex::thread::set_current_thread_name("Native Vulkan Completion");'
        if needle not in text:
            return text
        hdr = '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#if TARGET_OS_IPHONE\n#include <pthread.h>\n#endif\n#endif\n'
        hook = (
            needle + '\n'
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);\n'
            '#endif'
        )
        return hdr + text.replace(needle, hook, 1)

    patch_file(comp_cpp, boost_completion_qos, tag='IOS_COMPLETION_QOS_V1', quiet_miss=True)



def _sub_exact(text: str, old: str, new: str, what: str) -> str:
    if old not in text:
        raise RuntimeError(f'[PATCH][FATAL] Anchor miss: {what}')
    return text.replace(old, new, 1)


def patch_vulkan_tbdr_and_uma(pc: Path):
    """Atomic, transactional Apple A19 MAX-CEILING Vulkan patchset (v12.14) for app/src/gpu/backend/vulkan/:
    All 7 coupled files are transformed & verified in memory BEFORE any file is written:
    1. draw_cache.h: Pooled aux_pools_ (reset via vkResetDescriptorPool on Recycle), persistent
       LinearClampSampler(), and zero-heap pointer Framebuffer() overload.
    2. graphics.h: Optional loadOp parameters on MakeRenderPass / MakeGraphicsPipeline.
    3. resolve.inc: ZERO-ALLOC ResolvePass via EnsureDrawCache() + LOAD_OP_DONT_CARE.
    4. present.inc: ZERO-ALLOC OutputPass via EnsureDrawCache() + StageFront deferred clear flush +
       SetGammaRamp dirty flag + LOAD_OP_DONT_CARE for kind==0.
    5. output.inc: Cached gamma ramp (eliminates 1024-iter loop/pow per frame) + per-frame thermal AF
       governor update + strict oldest-first FIFO Present (constexpr kMaxPendingPresents=2u).
    6. draw.inc: Deferred LOAD_OP_CLEAR + depth>color guard + stack VkImageView[2] + retain dedup +
       thermal-aware AF cap (Nominal=16x, Fair=4x, Serious=2x, Critical=1x).
    7. backend.cpp: EnsureDrawCache() + kBatchOperationsMax=8192 + 3-slot UMA Ring UploadBuffer with
       per-range flush & [ios_uma_buf] telemetry + cached gamma ramp & thermal state.
    """
    vk = pc / 'app/src/gpu/backend/vulkan'
    tx_specs = (
        ('draw_cache.h', 'VK_TBDR_DRAW_CACHE_V1'),
        ('graphics.h',   'VK_TBDR_GRAPHICS_V2'),
        ('resolve.inc',  'VK_TBDR_RESOLVE_V3'),
        ('present.inc',  'VK_TBDR_PRESENT_V4'),
        ('output.inc',   'VK_TBDR_OUTPUT_V5'),
        ('draw.inc',     'VK_TBDR_DRAW_V5'),
        ('backend.cpp',  'VK_TBDR_UMA_BACKEND_V5'),
    )
    raw_map: dict[str, str] = {}
    already_patched = 0
    for fn, tag in tx_specs:
        p = vk / fn
        if not p.is_file():
            raise RuntimeError(f'[PATCH][FATAL] Missing Vulkan backend file: {p}')
        t = p.read_text(encoding='utf-8', errors='replace')
        if make_marker(tag) in t:
            already_patched += 1
        raw_map[fn] = t

    if already_patched == len(tx_specs):
        print('[PATCH][OK] Vulkan MAX-CEILING v12.14 already applied to all 7 files', flush=True)
        return
    if already_patched != 0:
        raise RuntimeError(f'[PATCH][FATAL] Partial Vulkan v12.14 state detected ({already_patched}/{len(tx_specs)}); clean upstream tree required')

    staged: dict[str, tuple[Path, str, str]] = {}

    # --- 1. draw_cache.h ---
    t = raw_map['draw_cache.h']
    t = _sub_exact(
        t,
        '  ~DrawCache() {\n'
        '    Recycle();\n'
        '    for (auto pool : pools_) vkDestroyDescriptorPool(device_, pool, nullptr);\n'
        '    for (const auto& [key, sampler] : samplers_) vkDestroySampler(device_, sampler, nullptr);\n'
        '  }',
        '  ~DrawCache() {\n'
        '    Recycle();\n'
        '    for (auto pool : pools_) vkDestroyDescriptorPool(device_, pool, nullptr);\n'
        '    for (auto pool : aux_pools_) vkDestroyDescriptorPool(device_, pool, nullptr);\n'
        '    for (const auto& [key, sampler] : samplers_) vkDestroySampler(device_, sampler, nullptr);\n'
        '  }',
        'draw_cache.h::~DrawCache',
    )
    t = _sub_exact(
        t,
        '  void Recycle() {\n'
        '    for (const auto& [key, framebuffer] : framebuffers_) vkDestroyFramebuffer(device_, framebuffer, nullptr);\n'
        '    for (const auto& [key, view] : views_) vkDestroyImageView(device_, view, nullptr);\n'
        '    framebuffers_.clear(); views_.clear(); groups_.clear();\n'
        '    used_slots_ = 0;\n'
        '  }',
        '  void Recycle() {\n'
        '    for (const auto& [key, framebuffer] : framebuffers_) vkDestroyFramebuffer(device_, framebuffer, nullptr);\n'
        '    for (const auto& [key, view] : views_) vkDestroyImageView(device_, view, nullptr);\n'
        '    framebuffers_.clear(); views_.clear(); groups_.clear();\n'
        '    used_slots_ = 0;\n'
        '    for (auto pool : aux_pools_) vkResetDescriptorPool(device_, pool, 0);\n'
        '    aux_pool_idx_ = 0;\n'
        '  }',
        'draw_cache.h::Recycle',
    )
    t = _sub_exact(
        t,
        '  VkResult Framebuffer(VkRenderPass pass, const std::vector<VkImageView>& attachments,\n'
        '                        uint32_t width, uint32_t height, uint32_t compatibility, VkFramebuffer& out) {\n'
        '    // All draw render passes come from MakeRenderPass: fixed RGBA8/D32S8,\n'
        '    // matching subpass structure. Only attachment presence and samples vary.\n'
        '    const FrameKey key{compatibility,\n'
        '        attachments.empty() ? 0 : std::bit_cast<uint64_t>(attachments[0]),\n'
        '        attachments.size() < 2 ? 0 : std::bit_cast<uint64_t>(attachments[1]), width, height};\n'
        '    if (auto it = framebuffers_.find(key); it != framebuffers_.end()) { out = it->second; return VK_SUCCESS; }\n'
        '    VkFramebufferCreateInfo info{VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO};\n'
        '    info.renderPass = pass; info.attachmentCount = uint32_t(attachments.size()); info.pAttachments = attachments.data();\n'
        '    info.width = width; info.height = height; info.layers = 1;\n'
        '    const auto result = vkCreateFramebuffer(device_, &info, nullptr, &out);\n'
        '    if (result == VK_SUCCESS) { framebuffers_.emplace(key, out); counters_.framebuffers.fetch_add(1, std::memory_order_relaxed); }\n'
        '    return result;\n'
        '  }',
        '  VkResult LinearClampSampler(VkSampler& out) {\n'
        '    if (!linear_clamp_sampler_) {\n'
        '      VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};\n'
        '      info.minFilter = info.magFilter = VK_FILTER_LINEAR;\n'
        '      info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;\n'
        '      info.addressModeU = info.addressModeV = info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;\n'
        '      info.maxLod = VK_LOD_CLAMP_NONE;\n'
        '      VkSampler made{};\n'
        '      if (const auto result = Sampler(info, made); result != VK_SUCCESS) return result;\n'
        '      linear_clamp_sampler_ = made;\n'
        '    }\n'
        '    out = linear_clamp_sampler_;\n'
        '    return VK_SUCCESS;\n'
        '  }\n'
        '  VkResult AllocAuxSet(VkDescriptorSetLayout layout, VkDescriptorSet& out) {\n'
        '    for (;;) {\n'
        '      if (aux_pool_idx_ < aux_pools_.size()) {\n'
        '        VkDescriptorSetAllocateInfo alloc{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};\n'
        '        alloc.descriptorPool = aux_pools_[aux_pool_idx_];\n'
        '        alloc.descriptorSetCount = 1;\n'
        '        alloc.pSetLayouts = &layout;\n'
        '        const VkResult r = vkAllocateDescriptorSets(device_, &alloc, &out);\n'
        '        if (r == VK_SUCCESS) return VK_SUCCESS;\n'
        '        if (r != VK_ERROR_OUT_OF_POOL_MEMORY && r != VK_ERROR_FRAGMENTED_POOL) return r;\n'
        '        ++aux_pool_idx_;\n'
        '        continue;\n'
        '      }\n'
        '      constexpr uint32_t kAuxSetsPerPool = 64;\n'
        '      const VkDescriptorPoolSize sizes[]{\n'
        '          {VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, kAuxSetsPerPool},\n'
        '          {VK_DESCRIPTOR_TYPE_SAMPLER, kAuxSetsPerPool},\n'
        '          {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, kAuxSetsPerPool},\n'
        '          {VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, kAuxSetsPerPool},\n'
        '      };\n'
        '      VkDescriptorPoolCreateInfo pool{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};\n'
        '      pool.maxSets = kAuxSetsPerPool;\n'
        '      pool.poolSizeCount = uint32_t(std::size(sizes));\n'
        '      pool.pPoolSizes = sizes;\n'
        '      VkDescriptorPool made{};\n'
        '      const VkResult pr = vkCreateDescriptorPool(device_, &pool, nullptr, &made);\n'
        '      if (pr != VK_SUCCESS) return pr;\n'
        '      aux_pools_.push_back(made);\n'
        '    }\n'
        '  }\n'
        '  VkResult Framebuffer(VkRenderPass pass, const VkImageView* attachments, uint32_t count,\n'
        '                        uint32_t width, uint32_t height, uint32_t compatibility, VkFramebuffer& out) {\n'
        '    const FrameKey key{compatibility,\n'
        '        count < 1 ? 0 : std::bit_cast<uint64_t>(attachments[0]),\n'
        '        count < 2 ? 0 : std::bit_cast<uint64_t>(attachments[1]), width, height};\n'
        '    if (auto it = framebuffers_.find(key); it != framebuffers_.end()) { out = it->second; return VK_SUCCESS; }\n'
        '    VkFramebufferCreateInfo info{VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO};\n'
        '    info.renderPass = pass; info.attachmentCount = count; info.pAttachments = attachments;\n'
        '    info.width = width; info.height = height; info.layers = 1;\n'
        '    const auto result = vkCreateFramebuffer(device_, &info, nullptr, &out);\n'
        '    if (result == VK_SUCCESS) { framebuffers_.emplace(key, out); counters_.framebuffers.fetch_add(1, std::memory_order_relaxed); }\n'
        '    return result;\n'
        '  }\n'
        '  VkResult Framebuffer(VkRenderPass pass, const std::vector<VkImageView>& attachments,\n'
        '                        uint32_t width, uint32_t height, uint32_t compatibility, VkFramebuffer& out) {\n'
        '    return Framebuffer(pass, attachments.data(), uint32_t(attachments.size()), width, height, compatibility, out);\n'
        '  }',
        'draw_cache.h::AuxPool_and_Framebuffer',
    )
    t = _sub_exact(
        t,
        '  VkSampler default_sampler_ = VK_NULL_HANDLE;\n'
        '  const VkDevice device_;\n'
        '  DrawCacheCounters& counters_;\n'
        '  std::vector<VkDescriptorPool> pools_;',
        '  VkSampler default_sampler_ = VK_NULL_HANDLE;\n'
        '  VkSampler linear_clamp_sampler_ = VK_NULL_HANDLE;\n'
        '  const VkDevice device_;\n'
        '  DrawCacheCounters& counters_;\n'
        '  std::vector<VkDescriptorPool> pools_;\n'
        '  std::vector<VkDescriptorPool> aux_pools_;\n'
        '  size_t aux_pool_idx_ = 0;',
        'draw_cache.h::members',
    )
    staged['draw_cache.h'] = (vk / 'draw_cache.h', 'VK_TBDR_DRAW_CACHE_V1', t)

    # --- 2. graphics.h ---
    t = raw_map['graphics.h']
    t = _sub_exact(
        t,
        'inline VkResult MakeRenderPass(VkDevice device, VkFormat color, bool depth, uint32_t samples, VkRenderPass& out) {\n'
        '  std::vector<VkAttachmentDescription> attachments;\n'
        '  auto add = [&](VkFormat format, VkImageLayout layout) {\n'
        '    VkAttachmentDescription a{};\n'
        '    a.format = format;\n'
        '    a.samples = VkSampleCountFlagBits(samples);\n'
        '    a.loadOp = a.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_LOAD;\n'
        '    a.storeOp = a.stencilStoreOp = VK_ATTACHMENT_STORE_OP_STORE;\n'
        '    a.initialLayout = a.finalLayout = layout;\n'
        '    attachments.push_back(a);\n'
        '  };\n'
        '  if (color != VK_FORMAT_UNDEFINED) add(color, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL);\n'
        '  VkAttachmentReference cr{0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};\n'
        '  VkAttachmentReference dr{uint32_t(attachments.size()), VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};\n'
        '  if (depth) add(VK_FORMAT_D32_SFLOAT_S8_UINT, dr.layout);',
        'inline VkResult MakeRenderPass(VkDevice device, VkFormat color, bool depth, uint32_t samples, VkRenderPass& out,\n'
        '                               VkAttachmentLoadOp color_load = VK_ATTACHMENT_LOAD_OP_LOAD,\n'
        '                               VkAttachmentLoadOp depth_load = VK_ATTACHMENT_LOAD_OP_LOAD,\n'
        '                               VkAttachmentLoadOp stencil_load = VK_ATTACHMENT_LOAD_OP_LOAD) {\n'
        '  std::vector<VkAttachmentDescription> attachments;\n'
        '  auto add = [&](VkFormat format, VkImageLayout layout, VkAttachmentLoadOp load_op, VkAttachmentLoadOp s_load_op) {\n'
        '    VkAttachmentDescription a{};\n'
        '    a.format = format;\n'
        '    a.samples = VkSampleCountFlagBits(samples);\n'
        '    a.loadOp = load_op;\n'
        '    a.stencilLoadOp = s_load_op;\n'
        '    a.storeOp = a.stencilStoreOp = VK_ATTACHMENT_STORE_OP_STORE;\n'
        '    a.initialLayout = a.finalLayout = layout;\n'
        '    attachments.push_back(a);\n'
        '  };\n'
        '  if (color != VK_FORMAT_UNDEFINED) add(color, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, color_load, VK_ATTACHMENT_LOAD_OP_DONT_CARE);\n'
        '  VkAttachmentReference cr{0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};\n'
        '  VkAttachmentReference dr{uint32_t(attachments.size()), VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};\n'
        '  if (depth) add(VK_FORMAT_D32_SFLOAT_S8_UINT, dr.layout, depth_load, stencil_load);',
        'graphics.h::MakeRenderPass',
    )
    t = _sub_exact(
        t,
        'inline NativeResult MakeGraphicsPipeline(VkDevice device, VkPipelineLayout layout, const PipelineDesc& d,\n'
        '    const std::map<std::string, uint32_t>& locations, PipelineSet::Pipeline& out,\n'
        '    VkFormat pass_color = VK_FORMAT_UNDEFINED, bool auxiliary = false) {',
        'inline NativeResult MakeGraphicsPipeline(VkDevice device, VkPipelineLayout layout, const PipelineDesc& d,\n'
        '    const std::map<std::string, uint32_t>& locations, PipelineSet::Pipeline& out,\n'
        '    VkFormat pass_color = VK_FORMAT_UNDEFINED, bool auxiliary = false,\n'
        '    VkAttachmentLoadOp aux_load_op = VK_ATTACHMENT_LOAD_OP_LOAD) {',
        'graphics.h::MakeGraphicsPipeline_sig',
    )
    t = _sub_exact(
        t,
        '  VkResult result = MakeRenderPass(device, auxiliary ? pass_color :\n'
        '      w[18] ? VK_FORMAT_R8G8B8A8_UNORM : VK_FORMAT_UNDEFINED, w[9], w[8], pipeline->pass);',
        '  VkResult result = MakeRenderPass(device, auxiliary ? pass_color :\n'
        '      w[18] ? VK_FORMAT_R8G8B8A8_UNORM : VK_FORMAT_UNDEFINED, w[9], w[8], pipeline->pass,\n'
        '      auxiliary ? aux_load_op : VK_ATTACHMENT_LOAD_OP_LOAD);',
        'graphics.h::MakeGraphicsPipeline_call',
    )
    staged['graphics.h'] = (vk / 'graphics.h', 'VK_TBDR_GRAPHICS_V2', t)

    # --- 3. resolve.inc (ZERO-ALLOC via EnsureDrawCache + LOAD_OP_DONT_CARE) ---
    t = raw_map['resolve.inc']
    t = _sub_exact(
        t,
        '    const auto made = MakeGraphicsPipeline(vulkan->vk, resolve_layout, desc, {}, pipeline,\n'
        '        depth ? VK_FORMAT_R32_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM, true);',
        '    const auto made = MakeGraphicsPipeline(vulkan->vk, resolve_layout, desc, {}, pipeline,\n'
        '        depth ? VK_FORMAT_R32_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM, true, VK_ATTACHMENT_LOAD_OP_DONT_CARE);',
        'resolve.inc::MakeGraphicsPipeline',
    )
    t = _sub_exact(
        t,
        '  auto resources = std::make_shared<GraphicsResources>(); resources->device = vulkan->vk;\n'
        '  batch.retained.push_back(resources); batch.retained.push_back(pipeline);\n'
        '  VkImageView input{}, output{};\n'
        '  if ((result = resources->View(source.Image(), depth ? VK_FORMAT_D32_SFLOAT_S8_UINT : VK_FORMAT_R8G8B8A8_UNORM,\n'
        '       depth ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, input)) != VK_SUCCESS ||\n'
        '      (result = resources->View(dest.Image(), depth ? VK_FORMAT_R32_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM,\n'
        '       VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, output)) != VK_SUCCESS) return fail("native-vulkan-resolve-view");\n'
        '  auto* p = static_cast<GraphicsPipeline*>(pipeline.get());\n'
        '  if ((result = resources->Framebuffer(p->pass, {output}, dest.width, dest.height)) != VK_SUCCESS)\n'
        '    return fail("native-vulkan-resolve-framebuffer");\n'
        '  VkDescriptorPoolSize size{VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1};\n'
        '  VkDescriptorPoolCreateInfo pool{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};\n'
        '  pool.maxSets = 1; pool.poolSizeCount = 1; pool.pPoolSizes = &size;\n'
        '  if ((result = vkCreateDescriptorPool(vulkan->vk, &pool, nullptr, &resources->pool)) != VK_SUCCESS)\n'
        '    return fail("native-vulkan-resolve-pool");\n'
        '  VkDescriptorSet set{};\n'
        '  VkDescriptorSetAllocateInfo alloc{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};\n'
        '  alloc.descriptorPool = resources->pool; alloc.descriptorSetCount = 1; alloc.pSetLayouts = &resolve_set;\n'
        '  if ((result = vkAllocateDescriptorSets(vulkan->vk, &alloc, &set)) != VK_SUCCESS) return fail("native-vulkan-resolve-set");\n'
        '  VkDescriptorImageInfo image{VK_NULL_HANDLE, input, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};\n'
        '  VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};\n'
        '  write.dstSet = set; write.descriptorCount = 1; write.descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE; write.pImageInfo = &image;\n'
        '  vkUpdateDescriptorSets(vulkan->vk, 1, &write, 0, nullptr);\n'
        '  batch.list->setFramebuffer(nullptr);\n'
        '  const auto commands = Commands();\n'
        '  Transition(commands, source.Image(), source.Aspect(), source.state, kShaderRead);\n'
        '  Transition(commands, dest.Image(), VK_IMAGE_ASPECT_COLOR_BIT, dest.state, kColorTarget, !dest.content_defined);\n'
        '  VkRenderPassBeginInfo begin{VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};\n'
        '  begin.renderPass = p->pass; begin.framebuffer = resources->framebuffer; begin.renderArea.extent = {dest.width, dest.height};',
        '  auto& resources = EnsureDrawCache();\n'
        '  batch.retained.push_back(pipeline);\n'
        '  VkImageView input{}, output{};\n'
        '  const VkFormat out_fmt = depth ? VK_FORMAT_R32_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM;\n'
        '  if ((result = resources.View(source.Image(), depth ? VK_FORMAT_D32_SFLOAT_S8_UINT : VK_FORMAT_R8G8B8A8_UNORM,\n'
        '       depth ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, input)) != VK_SUCCESS ||\n'
        '      (result = resources.View(dest.Image(), out_fmt,\n'
        '       VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, output)) != VK_SUCCESS) return fail("native-vulkan-resolve-view");\n'
        '  auto* p = static_cast<GraphicsPipeline*>(pipeline.get());\n'
        '  VkFramebuffer fb{};\n'
        '  if ((result = resources.Framebuffer(p->pass, &output, 1, dest.width, dest.height, 0x10000u | uint32_t(out_fmt), fb)) != VK_SUCCESS)\n'
        '    return fail("native-vulkan-resolve-framebuffer");\n'
        '  VkDescriptorSet set{};\n'
        '  if ((result = resources.AllocAuxSet(resolve_set, set)) != VK_SUCCESS) return fail("native-vulkan-resolve-set");\n'
        '  VkDescriptorImageInfo image{VK_NULL_HANDLE, input, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};\n'
        '  VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};\n'
        '  write.dstSet = set; write.descriptorCount = 1; write.descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE; write.pImageInfo = &image;\n'
        '  vkUpdateDescriptorSets(vulkan->vk, 1, &write, 0, nullptr);\n'
        '  batch.list->setFramebuffer(nullptr);\n'
        '  const auto commands = Commands();\n'
        '  Transition(commands, source.Image(), source.Aspect(), source.state, kShaderRead);\n'
        '  Transition(commands, dest.Image(), VK_IMAGE_ASPECT_COLOR_BIT, dest.state, kColorTarget, true);\n'
        '  VkRenderPassBeginInfo begin{VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};\n'
        '  begin.renderPass = p->pass; begin.framebuffer = fb; begin.renderArea.extent = {dest.width, dest.height};',
        'resolve.inc::ZeroAlloc_ResolvePass',
    )
    staged['resolve.inc'] = (vk / 'resolve.inc', 'VK_TBDR_RESOLVE_V3', t)

    # --- 4. present.inc (SetGammaRamp dirty + StageFront clear flush + ZERO-ALLOC OutputPass + LOAD_OP_DONT_CARE) ---
    t = raw_map['present.inc']
    t = _sub_exact(
        t,
        'bool Backend::SetGammaRamp(const std::array<uint16_t, 768>& words, std::string& evidence) {\n'
        '  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id()) return GraphicsError(evidence, "native-gamma-owner");\n'
        '  for (size_t i = 0; i < words.size(); ++i) state_->gamma[i] = words[i] >> 6;\n'
        '  evidence = "{\\"gamma\\":true}"; return true;\n'
        '}',
        'bool Backend::SetGammaRamp(const std::array<uint16_t, 768>& words, std::string& evidence) {\n'
        '  if (!state_->ready || state_->owner_thread != rex::thread::current_thread_system_id()) return GraphicsError(evidence, "native-gamma-owner");\n'
        '  for (size_t i = 0; i < words.size(); ++i) state_->gamma[i] = words[i] >> 6;\n'
        '  state_->gamma_ramp_dirty = true;\n'
        '  evidence = "{\\"gamma\\":true}"; return true;\n'
        '}',
        'present.inc::SetGammaRamp_dirty',
    )
    t = _sub_exact(
        t,
        '  VkImage image{}; SyncState* sync = nullptr; uint64_t* last = nullptr; uint32_t width = 0, height = 0;\n'
        '  if (auto it = s.textures.find(key); it != s.textures.end() && it->second.texture) {\n'
        '    auto& t = it->second;\n'
        '    if (t.depth || !t.content_defined) return GraphicsError(evidence, "native-present-content-undefined");\n'
        '    image = t.Image(); sync = &t.state; last = &t.last_use; width = t.width; height = t.height;\n'
        '  } else if (auto it = s.surfaces.find(key); it != s.surfaces.end() &&\n'
        '      it->second.desc.samples == 1 && it->second.desc.format == SurfaceFormat::Color8888) {\n'
        '    auto& t = it->second;\n'
        '    image = t.Image(); sync = &t.state; last = &t.last_use; width = t.desc.width; height = t.desc.height;\n'
        '  } else return GraphicsError(evidence, "native-stage-source-unknown");\n'
        '  auto& stage = s.stages[s.staged_frames % s.stages.size()];\n'
        '  if (stage.staged && !stage.presented) return GraphicsError(evidence, "native-stage-slot-not-presented");\n'
        '  const char* reason = nullptr; VkResult result = VK_SUCCESS;\n'
        '  if (!s.OpenBatch(reason, result)) return GraphicsError(evidence, reason, result);',
        '  VkImage image{}; SyncState* sync = nullptr; uint64_t* last = nullptr; uint32_t width = 0, height = 0;\n'
        '  State::Surface* surf_to_flush = nullptr;\n'
        '  if (auto it = s.textures.find(key); it != s.textures.end() && it->second.texture) {\n'
        '    auto& t = it->second;\n'
        '    if (t.depth || !t.content_defined) return GraphicsError(evidence, "native-present-content-undefined");\n'
        '    image = t.Image(); sync = &t.state; last = &t.last_use; width = t.width; height = t.height;\n'
        '  } else if (auto it = s.surfaces.find(key); it != s.surfaces.end() &&\n'
        '      it->second.desc.samples == 1 && it->second.desc.format == SurfaceFormat::Color8888) {\n'
        '    auto& t = it->second;\n'
        '    surf_to_flush = &t;\n'
        '    image = t.Image(); sync = &t.state; last = &t.last_use; width = t.desc.width; height = t.desc.height;\n'
        '  } else return GraphicsError(evidence, "native-stage-source-unknown");\n'
        '  auto& stage = s.stages[s.staged_frames % s.stages.size()];\n'
        '  if (stage.staged && !stage.presented) return GraphicsError(evidence, "native-stage-slot-not-presented");\n'
        '  const char* reason = nullptr; VkResult result = VK_SUCCESS;\n'
        '  if (!s.OpenBatch(reason, result)) return GraphicsError(evidence, reason, result);\n'
        '  if (surf_to_flush && surf_to_flush->HasPendingClear()) s.FlushPendingClear(*surf_to_flush);',
        'present.inc::StageFront',
    )
    t = _sub_exact(
        t,
        '  auto objects = std::make_shared<GraphicsResources>(); objects->device = vulkan->vk;\n'
        '  batch.retained.push_back(objects); batch.retained.push_back(input.image);\n'
        '  VkImageView source{}, target{};\n'
        '  VkResult result = objects->View(input.image->image, input.format, VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, source);\n'
        '  if (result == VK_SUCCESS) result = objects->View(output, format, VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, target);\n'
        '  if (result != VK_SUCCESS) return GraphicsError(evidence, "native-output-view", result);\n'
        '  VkSampler sampler{};\n'
        '  if (kind != 0) {\n'
        '    VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};\n'
        '    info.minFilter = info.magFilter = VK_FILTER_LINEAR; info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;\n'
        '    info.addressModeU = info.addressModeV = info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;\n'
        '    info.maxLod = VK_LOD_CLAMP_NONE;\n'
        '    if ((result = vkCreateSampler(vulkan->vk, &info, nullptr, &sampler)) != VK_SUCCESS)\n'
        '      return GraphicsError(evidence, "native-output-sampler", result);\n'
        '    objects->samplers.push_back(sampler);\n'
        '  }\n'
        '  std::vector<VkDescriptorPoolSize> sizes{{VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1},\n'
        '      {kind == 0 ? VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER : VK_DESCRIPTOR_TYPE_SAMPLER, 1}};\n'
        '  if (kind == 2) sizes.push_back({VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1});\n'
        '  VkDescriptorPoolCreateInfo pool{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};\n'
        '  pool.maxSets = 1; pool.poolSizeCount = uint32_t(sizes.size()); pool.pPoolSizes = sizes.data();\n'
        '  if ((result = vkCreateDescriptorPool(vulkan->vk, &pool, nullptr, &objects->pool)) != VK_SUCCESS)\n'
        '    return GraphicsError(evidence, "native-output-pool", result);\n'
        '  VkDescriptorSet set{};\n'
        '  VkDescriptorSetAllocateInfo alloc{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO};\n'
        '  alloc.descriptorPool = objects->pool; alloc.descriptorSetCount = 1; alloc.pSetLayouts = &output_sets[kind];\n'
        '  if ((result = vkAllocateDescriptorSets(vulkan->vk, &alloc, &set)) != VK_SUCCESS)\n'
        '    return GraphicsError(evidence, "native-output-set", result);\n'
        '  VkDescriptorImageInfo image{VK_NULL_HANDLE, source, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};\n'
        '  VkDescriptorImageInfo sampler_info{sampler, VK_NULL_HANDLE, VK_IMAGE_LAYOUT_UNDEFINED};\n'
        '  VkDescriptorImageInfo storage{VK_NULL_HANDLE, target, VK_IMAGE_LAYOUT_GENERAL};\n'
        '  VkDescriptorBufferInfo uniform{ramp, ramp_offset, 4096};\n'
        '  std::vector<VkWriteDescriptorSet> writes;\n'
        '  auto write = [&](uint32_t binding, VkDescriptorType type, const VkDescriptorImageInfo* image,\n'
        '                   const VkDescriptorBufferInfo* buffer = nullptr) {\n'
        '    VkWriteDescriptorSet w{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};\n'
        '    w.dstSet = set; w.dstBinding = binding; w.descriptorCount = 1; w.descriptorType = type;\n'
        '    w.pImageInfo = image; w.pBufferInfo = buffer; writes.push_back(w);\n'
        '  };\n'
        '  write(kind == 2 ? 1 : 0, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, &image);\n'
        '  if (kind == 0) write(1, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, nullptr, &uniform);\n'
        '  else write(kind == 2 ? 2 : 1, VK_DESCRIPTOR_TYPE_SAMPLER, &sampler_info);\n'
        '  if (kind == 2) write(0, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, &storage);\n'
        '  vkUpdateDescriptorSets(vulkan->vk, uint32_t(writes.size()), writes.data(), 0, nullptr);',
        '  auto& objects = EnsureDrawCache();\n'
        '  batch.retained.push_back(input.image);\n'
        '  VkImageView source{}, target{};\n'
        '  VkResult result = objects.View(input.image->image, input.format, VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, source);\n'
        '  if (result == VK_SUCCESS) result = objects.View(output, format, VK_IMAGE_ASPECT_COLOR_BIT, 1, false, kIdentityMapping, target);\n'
        '  if (result != VK_SUCCESS) return GraphicsError(evidence, "native-output-view", result);\n'
        '  VkSampler sampler{};\n'
        '  if (kind != 0) {\n'
        '    if ((result = objects.LinearClampSampler(sampler)) != VK_SUCCESS)\n'
        '      return GraphicsError(evidence, "native-output-sampler", result);\n'
        '  }\n'
        '  VkDescriptorSet set{};\n'
        '  if ((result = objects.AllocAuxSet(output_sets[kind], set)) != VK_SUCCESS)\n'
        '    return GraphicsError(evidence, "native-output-set", result);\n'
        '  VkDescriptorImageInfo image{VK_NULL_HANDLE, source, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};\n'
        '  VkDescriptorImageInfo sampler_info{sampler, VK_NULL_HANDLE, VK_IMAGE_LAYOUT_UNDEFINED};\n'
        '  VkDescriptorImageInfo storage{VK_NULL_HANDLE, target, VK_IMAGE_LAYOUT_GENERAL};\n'
        '  VkDescriptorBufferInfo uniform{ramp, ramp_offset, 4096};\n'
        '  VkWriteDescriptorSet writes[3]{};\n'
        '  uint32_t write_count = 0;\n'
        '  auto write = [&](uint32_t binding, VkDescriptorType type, const VkDescriptorImageInfo* img,\n'
        '                   const VkDescriptorBufferInfo* buffer = nullptr) {\n'
        '    auto& w = writes[write_count++];\n'
        '    w = {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};\n'
        '    w.dstSet = set; w.dstBinding = binding; w.descriptorCount = 1; w.descriptorType = type;\n'
        '    w.pImageInfo = img; w.pBufferInfo = buffer;\n'
        '  };\n'
        '  write(kind == 2 ? 1 : 0, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, &image);\n'
        '  if (kind == 0) write(1, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, nullptr, &uniform);\n'
        '  else write(kind == 2 ? 2 : 1, VK_DESCRIPTOR_TYPE_SAMPLER, &sampler_info);\n'
        '  if (kind == 2) write(0, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, &storage);\n'
        '  vkUpdateDescriptorSets(vulkan->vk, write_count, writes, 0, nullptr);',
        'present.inc::ZeroAlloc_OutputPass_head',
    )
    t = _sub_exact(
        t,
        '      const auto made = MakeGraphicsPipeline(vulkan->vk, output_layouts[kind], desc, {}, pipeline, format, true);',
        '      const auto made = MakeGraphicsPipeline(vulkan->vk, output_layouts[kind], desc, {}, pipeline, format, true,\n'
        '          kind == 0 ? VK_ATTACHMENT_LOAD_OP_DONT_CARE : VK_ATTACHMENT_LOAD_OP_LOAD);',
        'present.inc::OutputPass_pipeline',
    )
    t = _sub_exact(
        t,
        '    if ((result = objects->Framebuffer(p->pass, {target}, width, height)) != VK_SUCCESS)\n'
        '      return GraphicsError(evidence, "native-output-framebuffer", result);\n'
        '    Transition(commands, output, VK_IMAGE_ASPECT_COLOR_BIT, output_state, kColorTarget);\n'
        '    VkRenderPassBeginInfo begin{VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};\n'
        '    begin.renderPass = p->pass; begin.framebuffer = objects->framebuffer; begin.renderArea.extent = {width, height};',
        '    VkFramebuffer fb{};\n'
        '    if ((result = objects.Framebuffer(p->pass, &target, 1, width, height, 0x20000u | uint32_t(format), fb)) != VK_SUCCESS)\n'
        '      return GraphicsError(evidence, "native-output-framebuffer", result);\n'
        '    Transition(commands, output, VK_IMAGE_ASPECT_COLOR_BIT, output_state, kColorTarget, kind == 0);\n'
        '    VkRenderPassBeginInfo begin{VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};\n'
        '    begin.renderPass = p->pass; begin.framebuffer = fb; begin.renderArea.extent = {width, height};',
        'present.inc::OutputPass_fb_and_transition',
    )
    staged['present.inc'] = (vk / 'present.inc', 'VK_TBDR_PRESENT_V4', t)

    # --- 5. output.inc (FIFO Present + Cached Gamma Ramp + Per-frame Thermal AF Cap) ---
    t = raw_map['output.inc']
    t = _sub_exact(
        t,
        '  // Bound the presentation queue to one pending frame independently of render completion.\n'
        '  for (auto& back : s.back_images) if (back.pending) {\n'
        '    if (!s.WaitPresent(back.presented, evidence)) return false;\n'
        '    back.pending = false;\n'
        '  }',
        '  // On iOS triple-buffered swapchain, allow up to 2 pending presents (strict FIFO oldest-first).\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '  {\n'
        '    constexpr uint32_t kMaxPendingPresents = 2u;\n'
        '    const uint32_t max_pend = std::max<uint32_t>(1u, std::min<uint32_t>(kMaxPendingPresents,\n'
        '        uint32_t(s.back_images.size() > 1 ? s.back_images.size() - 1 : 1)));\n'
        '    for (;;) {\n'
        '      uint32_t pend = 0;\n'
        '      State::BackImage* oldest = nullptr;\n'
        '      for (auto& b : s.back_images) {\n'
        '        if (!b.pending) continue;\n'
        '        ++pend;\n'
        '        if (!oldest || b.present_seq < oldest->present_seq) oldest = &b;\n'
        '      }\n'
        '      if (pend < max_pend || !oldest) break;\n'
        '      if (!s.WaitPresent(oldest->presented, evidence)) return false;\n'
        '      oldest->pending = false;\n'
        '    }\n'
        '  }\n'
        '#else\n'
        '  for (auto& back : s.back_images) if (back.pending) {\n'
        '    if (!s.WaitPresent(back.presented, evidence)) return false;\n'
        '    back.pending = false;\n'
        '  }\n'
        '#endif',
        'output.inc::Present_fifo_wait',
    )
    t = _sub_exact(
        t,
        '  auto& back = s.back_images.at(index);',
        '  auto& back = s.back_images.at(index);\n'
        '  if (back.pending) {\n'
        '    if (!s.WaitPresent(back.presented, evidence)) return false;\n'
        '    back.pending = false;\n'
        '  }',
        'output.inc::Present_back_wait',
    )
    t = _sub_exact(
        t,
        '  auto* ramp = reinterpret_cast<uint32_t*>(page->buffer->mapped + ramp_offset);\n'
        '  const bool brightness = std::fabs(s.present_mode.brightness - 0.5f) > 0.001f;\n'
        '  const double exponent = 1.0 / std::clamp(1.0 + (double(s.present_mode.brightness) - 0.5) * 1.2, 0.1, 4.0);\n'
        '  for (uint32_t i = 0; i < 256; ++i) for (uint32_t channel = 0; channel < 4; ++channel) {\n'
        '    const uint32_t value = channel == 3 ? 0 : s.gamma[channel * 256 + i];\n'
        '    ramp[4 * i + channel] = brightness ? uint32_t(std::lround(1023.0 * std::pow(std::min(value, 1023u) / 1023.0, exponent))) : value;\n'
        '  }',
        '  auto* ramp = reinterpret_cast<uint32_t*>(page->buffer->mapped + ramp_offset);\n'
        '  if (s.gamma_ramp_dirty || std::fabs(s.cached_ramp_brightness - s.present_mode.brightness) > 1e-5f) {\n'
        '    const bool brightness = std::fabs(s.present_mode.brightness - 0.5f) > 0.001f;\n'
        '    const double exponent = 1.0 / std::clamp(1.0 + (double(s.present_mode.brightness) - 0.5) * 1.2, 0.1, 4.0);\n'
        '    for (uint32_t i = 0; i < 256; ++i) for (uint32_t channel = 0; channel < 4; ++channel) {\n'
        '      const uint32_t value = channel == 3 ? 0 : s.gamma[channel * 256 + i];\n'
        '      s.cached_gamma_ramp[4 * i + channel] = brightness ? uint32_t(std::lround(1023.0 * std::pow(std::min(value, 1023u) / 1023.0, exponent))) : value;\n'
        '    }\n'
        '    s.cached_ramp_brightness = s.present_mode.brightness;\n'
        '    s.gamma_ramp_dirty = false;\n'
        '  }\n'
        '  std::memcpy(ramp, s.cached_gamma_ramp.data(), 4096);\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '  s.UpdateThermalAnisoCap();\n'
        '#endif',
        'output.inc::Cached_gamma_and_thermal_af',
    )
    t = _sub_exact(
        t,
        '  back.pending = s.present_fences;',
        '  back.pending = s.present_fences;\n'
        '  if (back.pending) back.present_seq = ++s.next_present_seq;',
        'output.inc::Present_seq_stamp',
    )
    staged['output.inc'] = (vk / 'output.inc', 'VK_TBDR_OUTPUT_V5', t)

    # --- 6. draw.inc (EnsureDrawCache + Deferred LOAD_OP_CLEAR + stack VkImageView[2] + Thermal AF + Retain Dedup) ---
    t = raw_map['draw.inc']
    t = _sub_exact(
        t,
        '    auto color = s.surfaces.find(r.color_key), depth = s.surfaces.find(r.depth_key);\n'
        '    const bool has_color = color != s.surfaces.end();\n'
        '    const bool has_depth = (r.depth_enable || r.stencil_enable) && depth != s.surfaces.end();',
        '    auto color = s.surfaces.find(r.color_key), depth = s.surfaces.find(r.depth_key);\n'
        '    const bool has_color = color != s.surfaces.end();\n'
        '    bool has_depth = (r.depth_enable || r.stencil_enable) && depth != s.surfaces.end();\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '    if (!has_depth && has_color && r.depth_key && depth != s.surfaces.end() &&\n'
        '        depth->second.desc.format == SurfaceFormat::DepthStencil &&\n'
        '        depth->second.desc.samples == color->second.desc.samples &&\n'
        '        depth->second.desc.width >= color->second.desc.width &&\n'
        '        depth->second.desc.height >= color->second.desc.height) {\n'
        '      has_depth = true;\n'
        '    }\n'
        '#endif',
        'draw.inc::PrefetchPipelines_sticky_depth',
    )
    t = _sub_exact(
        t,
        '  if (r.depth_enable || r.stencil_enable) {\n'
        '    auto it = s.surfaces.find(r.depth_key);\n'
        '    if (it == s.surfaces.end() || it->second.desc.format != SurfaceFormat::DepthStencil) return fail("native-draw-depth-surface");\n'
        '    depth = &it->second;\n'
        '    if (color && (depth->desc.samples != color->desc.samples || depth->desc.width < color->desc.width ||\n'
        '                  depth->desc.height < color->desc.height)) return fail("native-draw-depth-surface");\n'
        '  }',
        '  if (r.depth_enable || r.stencil_enable) {\n'
        '    auto it = s.surfaces.find(r.depth_key);\n'
        '    if (it == s.surfaces.end() || it->second.desc.format != SurfaceFormat::DepthStencil) return fail("native-draw-depth-surface");\n'
        '    depth = &it->second;\n'
        '    if (color && (depth->desc.samples != color->desc.samples || depth->desc.width < color->desc.width ||\n'
        '                  depth->desc.height < color->desc.height)) return fail("native-draw-depth-surface");\n'
        '  }\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '  // TBDR RenderPass Merger: keep depth attached when depth/stencil test is disabled (pipeline has test=0, write=0)\n'
        '  // and keep active color attached during depth-only draws (pipeline has w[17]=1 -> colorWriteMask=0, VS-only).\n'
        '  if (!depth && color) {\n'
        '    if (r.depth_key) {\n'
        '      auto it = s.surfaces.find(r.depth_key);\n'
        '      if (it != s.surfaces.end() && it->second.desc.format == SurfaceFormat::DepthStencil &&\n'
        '          it->second.desc.samples == color->desc.samples &&\n'
        '          it->second.desc.width >= color->desc.width && it->second.desc.height >= color->desc.height) {\n'
        '        depth = &it->second;\n'
        '        ++s.edp_kept_d;\n'
        '      }\n'
        '    }\n'
        '    if (!depth && s.batch.draw_pass_active && s.batch.draw_color == color->Image() &&\n'
        '        s.batch.draw_depth_surf && s.batch.draw_depth_surf->desc.samples == color->desc.samples &&\n'
        '        s.batch.draw_depth_surf->desc.width >= color->desc.width &&\n'
        '        s.batch.draw_depth_surf->desc.height >= color->desc.height) {\n'
        '      depth = s.batch.draw_depth_surf;\n'
        '      ++s.edp_kept_d;\n'
        '    }\n'
        '  }\n'
        '  if (!color && r.depth_only && depth && s.batch.draw_pass_active &&\n'
        '      s.batch.draw_depth == depth->Image() && s.batch.draw_color_surf &&\n'
        '      s.batch.draw_color_surf->desc.samples == depth->desc.samples &&\n'
        '      s.batch.draw_color_surf->desc.width == depth->desc.width &&\n'
        '      s.batch.draw_color_surf->desc.height == depth->desc.height) {\n'
        '    color = s.batch.draw_color_surf;\n'
        '    ++s.edp_kept_c;\n'
        '  }\n'
        '#endif',
        'draw.inc::Sticky_depth_and_color_rp_merge',
    )
    t = _sub_exact(
        t,
        '  if (!s.batch.graphics) {\n'
        '    if (!s.free_draw_caches.empty()) {\n'
        '      s.batch.graphics = std::move(s.free_draw_caches.back()); s.free_draw_caches.pop_back();\n'
        '    } else s.batch.graphics = std::make_unique<DrawCache>(s.vulkan->vk, s.draw_counters);\n'
        '  }\n'
        '  auto& resources = *s.batch.graphics;\n'
        '  s.batch.retained.push_back(pipeline);',
        '  auto& resources = s.EnsureDrawCache();\n'
        '  if (pipeline.get() != s.batch.last_retained_pipeline) {\n'
        '    s.batch.retained.push_back(pipeline);\n'
        '    s.batch.last_retained_pipeline = pipeline.get();\n'
        '  }',
        'draw.inc::EnsureDrawCache_and_retain_dedup',
    )
    t = _sub_exact(
        t,
        '    sampler.anisotropyEnable = t.anisotropic;\n'
        '    sampler.maxAnisotropy = std::clamp(float(t.max_anisotropy), 1.0f, limits.maxSamplerAnisotropy);',
        '    const float max_af = std::min(limits.maxSamplerAnisotropy, s.thermal_aniso_cap);\n'
        '    sampler.anisotropyEnable = t.anisotropic && max_af > 1.0f;\n'
        '    sampler.maxAnisotropy = std::clamp(float(t.max_anisotropy), 1.0f, std::max(1.0f, max_af));',
        'draw.inc::Thermal_AF_cap',
    )
    t = _sub_exact(
        t,
        '  if (s.batch.draw_pass_active && (s.batch.draw_color != color_image || s.batch.draw_depth != depth_image))\n'
        '    s.EndDrawPass();\n'
        '  auto* p = static_cast<GraphicsPipeline*>(pipeline.get());\n'
        '  if (!s.batch.draw_pass_active) {\n'
        '    std::vector<VkImageView> attachments;\n'
        '    for (auto* surface : {color, depth}) if (surface) {\n'
        '      const bool is_depth = surface == depth;\n'
        '      Transition(commands, surface->Image(), surface->Aspect(), surface->state, is_depth ? kDepthTarget : kColorTarget);\n'
        '      VkImageView view{};\n'
        '      if ((result = resources.View(surface->Image(), is_depth ? VK_FORMAT_D32_SFLOAT_S8_UINT : VK_FORMAT_R8G8B8A8_UNORM,\n'
        '          surface->Aspect(), 1, false, kIdentityMapping, view)) != VK_SUCCESS) return fail("native-vulkan-target-view", result);\n'
        '      attachments.push_back(view);\n'
        '    }\n'
        '    VkFramebuffer framebuffer{};\n'
        '    const uint32_t compatibility = target.desc.samples | (color ? 0x100 : 0) | (depth ? 0x200 : 0);\n'
        '    if ((result = resources.Framebuffer(p->pass, attachments, target.desc.width, target.desc.height, compatibility, framebuffer)) != VK_SUCCESS)\n'
        '      return fail("native-vulkan-draw-framebuffer", result);\n'
        '    VkRenderPassBeginInfo begin{VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};\n'
        '    begin.renderPass = p->pass; begin.framebuffer = framebuffer;\n'
        '    begin.renderArea.extent = {target.desc.width, target.desc.height};\n'
        '    vkCmdBeginRenderPass(commands, &begin, VK_SUBPASS_CONTENTS_INLINE);',
        '  if (depth && (depth->pending_clear_depth || depth->pending_clear_stencil) &&\n'
        '      (depth->desc.width != target.desc.width || depth->desc.height != target.desc.height)) {\n'
        '    s.FlushPendingClear(*depth);\n'
        '  }\n'
        '  const bool clear_c = color && color->pending_clear_color;\n'
        '  const bool clear_d = depth && depth->pending_clear_depth;\n'
        '  const bool clear_s = depth && depth->pending_clear_stencil;\n'
        '  if (s.batch.draw_pass_active && (s.batch.draw_color != color_image || s.batch.draw_depth != depth_image || clear_c || clear_d || clear_s)) {\n'
        '    const bool rt_diff = (s.batch.draw_color != color_image || s.batch.draw_depth != depth_image);\n'
        '    s.EndDrawPass(rt_diff ? 1 : 2);\n'
        '  }\n'
        '  auto* p = static_cast<GraphicsPipeline*>(pipeline.get());\n'
        '  if (!s.batch.draw_pass_active) {\n'
        '    VkImageView attachments[2]{};\n'
        '    uint32_t attachment_count = 0;\n'
        '    std::array<VkClearValue, 2> clear_values{};\n'
        '    uint32_t clear_value_count = 0;\n'
        '    for (auto* surface : {color, depth}) if (surface) {\n'
        '      const bool is_depth = surface == depth;\n'
        '      const bool discard_surface = is_depth ? (clear_d && clear_s) : clear_c;\n'
        '      Transition(commands, surface->Image(), surface->Aspect(), surface->state,\n'
        '                 is_depth ? kDepthTarget : kColorTarget, discard_surface);\n'
        '      VkImageView view{};\n'
        '      if ((result = resources.View(surface->Image(), is_depth ? VK_FORMAT_D32_SFLOAT_S8_UINT : VK_FORMAT_R8G8B8A8_UNORM,\n'
        '          surface->Aspect(), 1, false, kIdentityMapping, view)) != VK_SUCCESS) return fail("native-vulkan-target-view", result);\n'
        '      attachments[attachment_count++] = view;\n'
        '      if (is_depth) {\n'
        '        clear_values[clear_value_count++].depthStencil = {surface->clear_depth_val, uint32_t(surface->clear_stencil_val)};\n'
        '      } else {\n'
        '        for (unsigned ci = 0; ci < 4; ++ci) clear_values[clear_value_count].color.float32[ci] = surface->clear_color_val[ci];\n'
        '        ++clear_value_count;\n'
        '      }\n'
        '    }\n'
        '    VkRenderPass active_pass = p->pass;\n'
        '    if (clear_c || clear_d || clear_s) {\n'
        '      if ((result = s.GetClearRenderPass(color != nullptr, depth != nullptr, target.desc.samples,\n'
        '                                         clear_c, clear_d, clear_s, active_pass)) != VK_SUCCESS)\n'
        '        return fail("native-vulkan-clear-render-pass", result);\n'
        '    }\n'
        '    VkFramebuffer framebuffer{};\n'
        '    const uint32_t compatibility = target.desc.samples | (color ? 0x100 : 0) | (depth ? 0x200 : 0);\n'
        '    if ((result = resources.Framebuffer(p->pass, attachments, attachment_count, target.desc.width, target.desc.height, compatibility, framebuffer)) != VK_SUCCESS)\n'
        '      return fail("native-vulkan-draw-framebuffer", result);\n'
        '    VkRenderPassBeginInfo begin{VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO};\n'
        '    begin.renderPass = active_pass; begin.framebuffer = framebuffer;\n'
        '    begin.renderArea.extent = {target.desc.width, target.desc.height};\n'
        '    if (clear_c || clear_d || clear_s) {\n'
        '      begin.clearValueCount = clear_value_count;\n'
        '      begin.pClearValues = clear_values.data();\n'
        '    }\n'
        '    vkCmdBeginRenderPass(commands, &begin, VK_SUBPASS_CONTENTS_INLINE);\n'
        '    if (clear_c) color->pending_clear_color = false;\n'
        '    if (clear_d) depth->pending_clear_depth = false;\n'
        '    if (clear_s) depth->pending_clear_stencil = false;\n'
        '    s.batch.draw_color_surf = color;\n'
        '    s.batch.draw_depth_surf = depth;',
        'draw.inc::DrawIndexed_rp',
    )
    staged['draw.inc'] = (vk / 'draw.inc', 'VK_TBDR_DRAW_V5', t)

    # --- 7. backend.cpp ---
    t = raw_map['backend.cpp']
    hdr = (
        '#if defined(__APPLE__)\n'
        '#include <TargetConditionals.h>\n'
        '#if TARGET_OS_IPHONE\n'
        '#include <dlfcn.h>\n'
        '#endif\n'
        '#endif\n'
        '#include <cstdio>\n'
        '#include <cstdlib>\n'
    )
    t = _sub_exact(
        t,
        'constexpr uint64_t kBatchOperationsMax = 2048;         // A longer batch closes without waiting.',
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        'constexpr uint64_t kBatchOperationsMax = 8192;         // Keep full scene in 1 batch on Apple TBDR.\n'
        '#else\n'
        'constexpr uint64_t kBatchOperationsMax = 2048;         // A longer batch closes without waiting.\n'
        '#endif',
        'backend.cpp::kBatchOperationsMax',
    )
    t = _sub_exact(
        t,
        '  VkCommandBuffer DrawCommands() const { return static_cast<plume::VulkanCommandList*>(batch.list.get())->vk; }',
        '  DrawCache& EnsureDrawCache() {\n'
        '    if (!batch.graphics) {\n'
        '      if (!free_draw_caches.empty()) {\n'
        '        batch.graphics = std::move(free_draw_caches.back());\n'
        '        free_draw_caches.pop_back();\n'
        '      } else {\n'
        '        batch.graphics = std::make_unique<DrawCache>(vulkan->vk, draw_counters);\n'
        '      }\n'
        '    }\n'
        '    return *batch.graphics;\n'
        '  }\n'
        '  VkCommandBuffer DrawCommands() const { return static_cast<plume::VulkanCommandList*>(batch.list.get())->vk; }',
        'backend.cpp::EnsureDrawCache',
    )
    t = _sub_exact(
        t,
        '  void EndDrawPass() {\n'
        '    if (!batch.draw_pass_active) return;\n'
        '    vkCmdEndRenderPass(DrawCommands());\n'
        '    batch.draw_pass_active = false;\n'
        '    batch.draw_bindings_valid = false;\n'
        '  }\n'
        '  // Transfers, clears, auxiliary passes and submission leave the draw pass.\n'
        '  VkCommandBuffer Commands() { EndDrawPass(); return DrawCommands(); }\n'
        '  void DrawTransition(VkImage image, VkImageAspectFlags aspect, SyncState& state, const Use& use) {\n'
        '    SyncState next = state;\n'
        '    VkPipelineStageFlags stages{}; VkAccessFlags access{};\n'
        '    if (Synchronize(next, use, state.layout != use.layout, stages, access)) EndDrawPass();\n'
        '    Transition(DrawCommands(), image, aspect, state, use);\n'
        '  }\n'
        '  void DrawTransition(VkBuffer buffer, SyncState& state, const Use& use) {\n'
        '    SyncState next = state;\n'
        '    VkPipelineStageFlags stages{}; VkAccessFlags access{};\n'
        '    if (Synchronize(next, use, false, stages, access)) EndDrawPass();\n'
        '    Transition(DrawCommands(), buffer, state, use);\n'
        '  }',
        '  uint32_t edp_frames = 0;\n'
        '  uint64_t edp_total = 0, edp_sw_rt = 0, edp_sw_clr = 0, edp_clr = 0, edp_res = 0;\n'
        '  uint64_t edp_tex_up = 0, edp_tex_tr = 0, edp_buf_tr = 0, edp_other = 0, edp_kept_d = 0, edp_kept_c = 0;\n'
        '  void EndDrawPass(int why = 0) {\n'
        '    if (!batch.draw_pass_active) return;\n'
        '    ++edp_total;\n'
        '    switch (why) {\n'
        '      case 1: ++edp_sw_rt; break;\n'
        '      case 2: ++edp_sw_clr; break;\n'
        '      case 3: ++edp_clr; break;\n'
        '      case 4: ++edp_res; break;\n'
        '      case 5: ++edp_tex_up; break;\n'
        '      case 6: ++edp_tex_tr; break;\n'
        '      case 7: ++edp_buf_tr; break;\n'
        '      default: ++edp_other; break;\n'
        '    }\n'
        '    vkCmdEndRenderPass(DrawCommands());\n'
        '    batch.draw_pass_active = false;\n'
        '    batch.draw_bindings_valid = false;\n'
        '    batch.draw_color_surf = nullptr;\n'
        '    batch.draw_depth_surf = nullptr;\n'
        '  }\n'
        '  // Transfers, clears, auxiliary passes and submission leave the draw pass.\n'
        '  VkCommandBuffer Commands(int why = 0) { EndDrawPass(why); return DrawCommands(); }\n'
        '  void DrawTransition(VkImage image, VkImageAspectFlags aspect, SyncState& state, const Use& use) {\n'
        '    SyncState next = state;\n'
        '    VkPipelineStageFlags stages{}; VkAccessFlags access{};\n'
        '    if (Synchronize(next, use, state.layout != use.layout, stages, access)) EndDrawPass(6);\n'
        '    Transition(DrawCommands(), image, aspect, state, use);\n'
        '  }\n'
        '  void DrawTransition(VkBuffer buffer, SyncState& state, const Use& use) {\n'
        '    SyncState next = state;\n'
        '    VkPipelineStageFlags stages{}; VkAccessFlags access{};\n'
        '    if (Synchronize(next, use, false, stages, access)) EndDrawPass(7);\n'
        '    Transition(DrawCommands(), buffer, state, use);\n'
        '  }',
        'backend.cpp::EndDrawPass_edp_prof',
    )
    t = _sub_exact(
        t,
        '  struct Batch {',
        '  struct Surface;\n'
        '  struct Batch {',
        'backend.cpp::Forward_decl_Surface',
    )
    t = _sub_exact(
        t,
        '    bool draw_pass_active = false;\n'
        '    VkImage draw_color{}, draw_depth{};',
        '    bool draw_pass_active = false;\n'
        '    VkImage draw_color{}, draw_depth{};\n'
        '    Surface* draw_color_surf = nullptr;\n'
        '    Surface* draw_depth_surf = nullptr;',
        'backend.cpp::Batch_surf_ptrs',
    )
    t = _sub_exact(
        t,
        '  state_->surfaces.erase(it);',
        '  if (state_->batch.draw_color_surf == &it->second || state_->batch.draw_depth_surf == &it->second) {\n'
        '    state_->EndDrawPass(0);\n'
        '  }\n'
        '  state_->surfaces.erase(it);',
        'backend.cpp::DestroySurface_clear_surf_ptrs',
    )
    t = _sub_exact(
        t,
        '  const VkCommandBuffer commands = state_->Commands();\n'
        '  Transition(commands, s.image->image, VK_IMAGE_ASPECT_COLOR_BIT, s.state, kCopyDest, true);',
        '  const VkCommandBuffer commands = state_->Commands(5);\n'
        '  Transition(commands, s.image->image, VK_IMAGE_ASPECT_COLOR_BIT, s.state, kCopyDest, true);',
        'backend.cpp::UploadSampled_edp_tag',
    )
    t = _sub_exact(
        t,
        '    VkImageAspectFlags Aspect() const {\n'
        '      return desc.format == SurfaceFormat::DepthStencil ? VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT\n'
        '                                                        : VK_IMAGE_ASPECT_COLOR_BIT;\n'
        '    }\n'
        '  };',
        '    VkImageAspectFlags Aspect() const {\n'
        '      return desc.format == SurfaceFormat::DepthStencil ? VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT\n'
        '                                                        : VK_IMAGE_ASPECT_COLOR_BIT;\n'
        '    }\n'
        '    bool pending_clear_color = false;\n'
        '    bool pending_clear_depth = false;\n'
        '    bool pending_clear_stencil = false;\n'
        '    std::array<float, 4> clear_color_val{};\n'
        '    float clear_depth_val = 1.0f;\n'
        '    uint8_t clear_stencil_val = 0;\n'
        '    bool HasPendingClear() const { return pending_clear_color || pending_clear_depth || pending_clear_stencil; }\n'
        '  };\n'
        '  std::unordered_map<uint32_t, VkRenderPass> clear_render_passes;\n'
        '  VkResult GetClearRenderPass(bool has_color, bool has_depth, uint32_t samples,\n'
        '                              bool clear_c, bool clear_d, bool clear_s, VkRenderPass& out) {\n'
        '    const uint32_t rp_key = (samples & 0xFu) | (has_color ? 0x10u : 0u) | (has_depth ? 0x20u : 0u) |\n'
        '                            (clear_c ? 0x40u : 0u) | (clear_d ? 0x80u : 0u) | (clear_s ? 0x100u : 0u);\n'
        '    if (auto it = clear_render_passes.find(rp_key); it != clear_render_passes.end()) {\n'
        '      out = it->second;\n'
        '      return VK_SUCCESS;\n'
        '    }\n'
        '    VkRenderPass made = VK_NULL_HANDLE;\n'
        '    const VkResult r = MakeRenderPass(\n'
        '        vulkan->vk, has_color ? VK_FORMAT_R8G8B8A8_UNORM : VK_FORMAT_UNDEFINED, has_depth, samples, made,\n'
        '        clear_c ? VK_ATTACHMENT_LOAD_OP_CLEAR : VK_ATTACHMENT_LOAD_OP_LOAD,\n'
        '        clear_d ? VK_ATTACHMENT_LOAD_OP_CLEAR : VK_ATTACHMENT_LOAD_OP_LOAD,\n'
        '        clear_s ? VK_ATTACHMENT_LOAD_OP_CLEAR : VK_ATTACHMENT_LOAD_OP_LOAD);\n'
        '    if (r == VK_SUCCESS) {\n'
        '      clear_render_passes.emplace(rp_key, made);\n'
        '      out = made;\n'
        '    }\n'
        '    return r;\n'
        '  }\n'
        '  void FlushPendingClear(Surface& surface) {\n'
        '    if (!surface.HasPendingClear()) return;\n'
        '    plume::RenderCommandList& list = *batch.list;\n'
        '    const VkCommandBuffer commands = Commands();\n'
        '    const bool is_depth = surface.desc.format == SurfaceFormat::DepthStencil;\n'
        '    const plume::RenderRect full(0, 0, int32_t(surface.desc.width), int32_t(surface.desc.height));\n'
        '    if (!is_depth && surface.pending_clear_color) {\n'
        '      Transition(commands, surface.Image(), surface.Aspect(), surface.state, kColorTarget, true);\n'
        '      list.setFramebuffer(surface.framebuffer.get());\n'
        '      list.clearColor(0, plume::RenderColor(surface.clear_color_val[0], surface.clear_color_val[1],\n'
        '                                            surface.clear_color_val[2], surface.clear_color_val[3]), &full, 1);\n'
        '      list.setFramebuffer(nullptr);\n'
        '      surface.pending_clear_color = false;\n'
        '      surface.last_use = batch.sequence;\n'
        '    } else if (is_depth && (surface.pending_clear_depth || surface.pending_clear_stencil)) {\n'
        '      Transition(commands, surface.Image(), surface.Aspect(), surface.state, kDepthTarget,\n'
        '                 surface.pending_clear_depth && surface.pending_clear_stencil);\n'
        '      list.setFramebuffer(surface.framebuffer.get());\n'
        '      list.clearDepthStencil(surface.pending_clear_depth, surface.pending_clear_stencil,\n'
        '                             surface.clear_depth_val, surface.clear_stencil_val, &full, 1);\n'
        '      list.setFramebuffer(nullptr);\n'
        '      surface.pending_clear_depth = false;\n'
        '      surface.pending_clear_stencil = false;\n'
        '      surface.last_use = batch.sequence;\n'
        '    }\n'
        '  }',
        'backend.cpp::Surface_pending_clear',
    )
    t = _sub_exact(
        t,
        '  struct Buffer {\n'
        '    std::shared_ptr<VmaBuffer> buffer;\n'
        '    uint32_t bytes = 0;\n'
        '    uint64_t version = 0, last_use = 0;\n'
        '    SyncState state;\n'
        '  };',
        '  struct Buffer {\n'
        '    struct RingSlot {\n'
        '      std::shared_ptr<VmaBuffer> buffer;\n'
        '      uint64_t last_use = 0;\n'
        '      SyncState state;\n'
        '    };\n'
        '    std::shared_ptr<VmaBuffer> buffer;\n'
        '    uint32_t bytes = 0;\n'
        '    uint64_t version = 0, last_use = 0;\n'
        '    SyncState state;\n'
        '    std::vector<RingSlot> ring;\n'
        '  };\n'
        '  uint64_t uma_direct_hits = 0, uma_ring_hits = 0, uma_staging_fallbacks = 0;',
        'backend.cpp::Buffer_ring_struct',
    )
    t = _sub_exact(
        t,
        '  std::array<uint16_t, 768> gamma{};',
        '  std::array<uint16_t, 768> gamma{};\n'
        '  std::array<uint32_t, 1024> cached_gamma_ramp{};\n'
        '  bool gamma_ramp_dirty = true;\n'
        '  float cached_ramp_brightness = -1.0f;\n'
        '  float thermal_aniso_cap = 16.0f;\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '  void UpdateThermalAnisoCap() {\n'
        '    static int enabled = -1;\n'
        '    if (enabled < 0) {\n'
        '      const char* v = std::getenv("NARUTO_IOS_THERMAL_AF");\n'
        '      enabled = (v && v[0] == \'0\') ? 0 : 1;\n'
        '    }\n'
        '    if (!enabled) {\n'
        '      thermal_aniso_cap = 16.0f;\n'
        '    } else {\n'
        '      using ThermalFn = int (*)(void);\n'
        '      static ThermalFn fn = reinterpret_cast<ThermalFn>(dlsym(RTLD_DEFAULT, "naruto_ios_get_thermal_state"));\n'
        '      const int st = fn ? fn() : 0;\n'
        '      thermal_aniso_cap = (st <= 0) ? 16.0f : (st == 1) ? 4.0f : (st == 2) ? 2.0f : 1.0f;\n'
        '    }\n'
        '    if (++edp_frames >= 120u) {\n'
        '      const double inv = 1.0 / double(edp_frames);\n'
        '      std::fprintf(stderr, "[ios_edp] rp_end=%.1f | sw_rt=%.1f sw_clr=%.1f clr=%.1f res=%.1f tex_up=%.1f tex_tr=%.1f buf_tr=%.1f other=%.1f | kept_d=%.1f kept_c=%.1f\\n",\n'
        '                   double(edp_total) * inv, double(edp_sw_rt) * inv, double(edp_sw_clr) * inv,\n'
        '                   double(edp_clr) * inv, double(edp_res) * inv, double(edp_tex_up) * inv,\n'
        '                   double(edp_tex_tr) * inv, double(edp_buf_tr) * inv, double(edp_other) * inv,\n'
        '                   double(edp_kept_d) * inv, double(edp_kept_c) * inv);\n'
        '      edp_frames = 0; edp_total = edp_sw_rt = edp_sw_clr = edp_clr = edp_res = 0;\n'
        '      edp_tex_up = edp_tex_tr = edp_buf_tr = edp_other = edp_kept_d = edp_kept_c = 0;\n'
        '    }\n'
        '  }\n'
        '#endif',
        'backend.cpp::Gamma_and_thermal_state',
    )
    t = _sub_exact(
        t,
        '    pipelines.clear(); resolve_pipelines.clear(); pipeline_descs.clear();',
        '    for (auto& [k, rp] : clear_render_passes) if (rp) vkDestroyRenderPass(vulkan->vk, rp, nullptr);\n'
        '    clear_render_passes.clear();\n'
        '    pipelines.clear(); resolve_pipelines.clear(); pipeline_descs.clear();',
        'backend.cpp::ReleaseGraphics_clear_rps',
    )
    t = _sub_exact(
        t,
        '  plume::RenderCommandList& list = *state_->batch.list;\n'
        '  const VkCommandBuffer commands = state_->Commands();\n'
        '  for (auto* surface : colors) {\n'
        '    HostRect rect;\n'
        '    Transition(commands, surface->Image(), surface->Aspect(), surface->state, kColorTarget);\n'
        '    if (ClearRect(state_->render_mode.scale, request, surface->desc.width, surface->desc.height, rect)) {\n'
        '      const plume::RenderRect clear(rect.left, rect.top, rect.right, rect.bottom);\n'
        '      list.setFramebuffer(surface->framebuffer.get());\n'
        '      list.clearColor(0, plume::RenderColor(request.color[0], request.color[1], request.color[2], request.color[3]),\n'
        '                      &clear, 1);\n'
        '      list.setFramebuffer(nullptr);\n'
        '    }\n'
        '  }\n'
        '  if (depth) {\n'
        '    HostRect rect;\n'
        '    Transition(commands, depth->Image(), depth->Aspect(), depth->state, kDepthTarget);\n'
        '    if (ClearRect(state_->render_mode.scale, request, depth->desc.width, depth->desc.height, rect)) {\n'
        '      const plume::RenderRect clear(rect.left, rect.top, rect.right, rect.bottom);\n'
        '      list.setFramebuffer(depth->framebuffer.get());\n'
        '      list.clearDepthStencil(request.clear_depth, request.clear_stencil, request.depth, request.stencil, &clear, 1);\n'
        '      list.setFramebuffer(nullptr);\n'
        '    }\n'
        '  }',
        '  plume::RenderCommandList& list = *state_->batch.list;\n'
        '  for (auto* surface : colors) {\n'
        '    HostRect rect;\n'
        '    if (!ClearRect(state_->render_mode.scale, request, surface->desc.width, surface->desc.height, rect)) continue;\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '    if (rect.left == 0 && rect.top == 0 && rect.right == int32_t(surface->desc.width) && rect.bottom == int32_t(surface->desc.height)) {\n'
        '      if (state_->batch.draw_pass_active && state_->batch.draw_color == surface->Image()) state_->EndDrawPass(3);\n'
        '      surface->pending_clear_color = true;\n'
        '      for (unsigned ci = 0; ci < 4; ++ci) surface->clear_color_val[ci] = request.color[ci];\n'
        '      continue;\n'
        '    }\n'
        '    if (surface->HasPendingClear()) state_->FlushPendingClear(*surface);\n'
        '#endif\n'
        '    const VkCommandBuffer commands = state_->Commands();\n'
        '    Transition(commands, surface->Image(), surface->Aspect(), surface->state, kColorTarget);\n'
        '    const plume::RenderRect clear(rect.left, rect.top, rect.right, rect.bottom);\n'
        '    list.setFramebuffer(surface->framebuffer.get());\n'
        '    list.clearColor(0, plume::RenderColor(request.color[0], request.color[1], request.color[2], request.color[3]),\n'
        '                    &clear, 1);\n'
        '    list.setFramebuffer(nullptr);\n'
        '  }\n'
        '  if (depth) {\n'
        '    HostRect rect;\n'
        '    if (ClearRect(state_->render_mode.scale, request, depth->desc.width, depth->desc.height, rect)) {\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '      if (rect.left == 0 && rect.top == 0 && rect.right == int32_t(depth->desc.width) && rect.bottom == int32_t(depth->desc.height)) {\n'
        '        if (state_->batch.draw_pass_active && state_->batch.draw_depth == depth->Image()) state_->EndDrawPass(3);\n'
        '        if (request.clear_depth) { depth->pending_clear_depth = true; depth->clear_depth_val = request.depth; }\n'
        '        if (request.clear_stencil) { depth->pending_clear_stencil = true; depth->clear_stencil_val = request.stencil; }\n'
        '      } else {\n'
        '        if (depth->HasPendingClear()) state_->FlushPendingClear(*depth);\n'
        '        const VkCommandBuffer commands = state_->Commands();\n'
        '        Transition(commands, depth->Image(), depth->Aspect(), depth->state, kDepthTarget);\n'
        '        const plume::RenderRect clear(rect.left, rect.top, rect.right, rect.bottom);\n'
        '        list.setFramebuffer(depth->framebuffer.get());\n'
        '        list.clearDepthStencil(request.clear_depth, request.clear_stencil, request.depth, request.stencil, &clear, 1);\n'
        '        list.setFramebuffer(nullptr);\n'
        '      }\n'
        '#else\n'
        '      const VkCommandBuffer commands = state_->Commands();\n'
        '      Transition(commands, depth->Image(), depth->Aspect(), depth->state, kDepthTarget);\n'
        '      const plume::RenderRect clear(rect.left, rect.top, rect.right, rect.bottom);\n'
        '      list.setFramebuffer(depth->framebuffer.get());\n'
        '      list.clearDepthStencil(request.clear_depth, request.clear_stencil, request.depth, request.stencil, &clear, 1);\n'
        '      list.setFramebuffer(nullptr);\n'
        '#endif\n'
        '    }\n'
        '  }',
        'backend.cpp::ClearSurfaces',
    )
    t = _sub_exact(
        t,
        '  const VkCommandBuffer commands = state_->Commands();\n'
        '  const char* method = "copy-region";',
        '  if (source.HasPendingClear()) state_->FlushPendingClear(source);\n'
        '  const VkCommandBuffer commands = state_->Commands(4);\n'
        '  const char* method = "copy-region";',
        'backend.cpp::ResolveSurface_flush',
    )
    t = _sub_exact(
        t,
        '  if (!state_->completion->WaitFor(after_fence, kWaitBudget)) return fail("native-read-surface-wait", VK_TIMEOUT);',
        '  if (!state_->completion->WaitFor(after_fence, kWaitBudget)) return fail("native-read-surface-wait", VK_TIMEOUT);\n'
        '  if (surface.HasPendingClear()) {\n'
        '    if (!state_->OpenBatch(reason, result)) return fail(reason, result);\n'
        '    state_->FlushPendingClear(surface);\n'
        '    if (!state_->CloseBatch(reason, result)) return fail(reason, result);\n'
        '    if (!state_->completion->WaitFor(surface.last_use, kWaitBudget)) return fail("native-read-surface-wait", VK_TIMEOUT);\n'
        '  }',
        'backend.cpp::ReadSurface_flush',
    )
    t = _sub_exact(
        t,
        '    if (b.buffer) {  // A grown buffer: the old one leaves at once or retired with its sequence.\n'
        '      if (state_->InFlight(b.last_use)) {\n'
        '        state_->retired_buffers.push_back(b);\n'
        '        ++state_->buffers_retired;\n'
        '      } else {\n'
        '        ++state_->buffers_released;\n'
        '      }\n'
        '      b.buffer.reset();\n'
        '    }\n'
        '    result = CreateBuffer(state_->vulkan->allocator, u.bytes,\n'
        '                          VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT |\n'
        '                              VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT, 0, b.buffer);',
        '    if (b.buffer) {  // A grown buffer: retire active slot + any in-flight ring slots.\n'
        '      uint64_t max_use = b.last_use;\n'
        '      for (const auto& sl : b.ring) max_use = std::max(max_use, sl.last_use);\n'
        '      if (state_->InFlight(max_use)) {\n'
        '        b.last_use = max_use;\n'
        '        state_->retired_buffers.push_back(std::move(b));\n'
        '        ++state_->buffers_retired;\n'
        '      } else {\n'
        '        ++state_->buffers_released;\n'
        '      }\n'
        '      b = {};\n'
        '    }\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '    result = CreateBuffer(state_->vulkan->allocator, u.bytes,\n'
        '                          VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT |\n'
        '                              VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT,\n'
        '                          VMA_ALLOCATION_CREATE_HOST_ACCESS_SEQUENTIAL_WRITE_BIT, b.buffer);\n'
        '#else\n'
        '    result = CreateBuffer(state_->vulkan->allocator, u.bytes,\n'
        '                          VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT |\n'
        '                              VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT, 0, b.buffer);\n'
        '#endif',
        'backend.cpp::UploadBuffer_create',
    )
    t = _sub_exact(
        t,
        '  State::UploadPage* page = nullptr;\n'
        '  VkDeviceSize page_offset = 0;\n'
        '  if (!state_->Upload(range_bytes, page, page_offset, result)) return fail("native-upload-buffer-page", result);\n'
        '  std::vector<VkBufferCopy> copies;\n'
        '  copies.reserve(u.ranges.size());\n'
        '  VkDeviceSize at = page_offset;\n'
        '  for (const auto& [offset, data] : u.ranges) {\n'
        '    std::memcpy(page->buffer->mapped + at, data.data(), data.size());\n'
        '    copies.push_back({at, offset, data.size()});\n'
        '    at += data.size();\n'
        '  }\n'
        '  const VkCommandBuffer commands = state_->Commands();\n'
        '  Transition(commands, b.buffer->buffer, b.state, kBufferCopyDest);\n'
        '  vkCmdCopyBuffer(commands, page->buffer->buffer, b.buffer->buffer, uint32_t(copies.size()), copies.data());\n'
        '  Transition(commands, b.buffer->buffer, b.state, kBufferDraw);\n'
        '  b.version = u.version;\n'
        '  b.last_use = state_->batch.sequence;',
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '  {\n'
        '    bool uma_written = false;\n'
        '    const bool full_update = (u.ranges.size() == 1 && u.ranges[0].first == 0 && u.ranges[0].second.size() == u.bytes);\n'
        '    const bool busy = !create && (state_->InFlight(b.last_use) || b.last_use == state_->batch.sequence);\n'
        '    if (b.buffer->mapped && !busy) {\n'
        '      for (const auto& [offset, data] : u.ranges) {\n'
        '        std::memcpy(b.buffer->mapped + offset, data.data(), data.size());\n'
        '        result = vmaFlushAllocation(state_->vulkan->allocator, b.buffer->allocation, offset, data.size());\n'
        '        if (result != VK_SUCCESS) return fail("native-upload-buffer-uma-flush", result);\n'
        '      }\n'
        '      b.state = {VK_IMAGE_LAYOUT_UNDEFINED, VK_PIPELINE_STAGE_VERTEX_INPUT_BIT,\n'
        '                 VK_PIPELINE_STAGE_VERTEX_INPUT_BIT, VK_PIPELINE_STAGE_VERTEX_INPUT_BIT,\n'
        '                 0, VK_ACCESS_VERTEX_ATTRIBUTE_READ_BIT | VK_ACCESS_INDEX_READ_BIT};\n'
        '      b.version = u.version;\n'
        '      b.last_use = state_->batch.sequence;\n'
        '      ++state_->uma_direct_hits;\n'
        '      uma_written = true;\n'
        '    } else if (busy && full_update && b.buffer->mapped) {\n'
        '      size_t free_idx = b.ring.size();\n'
        '      for (size_t ri = 0; ri < b.ring.size(); ++ri) {\n'
        '        const auto& sl = b.ring[ri];\n'
        '        if (sl.buffer && sl.buffer->mapped && sl.buffer->size == u.bytes &&\n'
        '            !state_->InFlight(sl.last_use) && sl.last_use != state_->batch.sequence) {\n'
        '          free_idx = ri;\n'
        '          break;\n'
        '        }\n'
        '      }\n'
        '      if (free_idx < b.ring.size()) {\n'
        '        State::Buffer::RingSlot prev{std::move(b.buffer), b.last_use, b.state};\n'
        '        b.buffer = std::move(b.ring[free_idx].buffer);\n'
        '        b.ring[free_idx] = std::move(prev);\n'
        '        std::memcpy(b.buffer->mapped, u.ranges[0].second.data(), u.bytes);\n'
        '        result = vmaFlushAllocation(state_->vulkan->allocator, b.buffer->allocation, 0, u.bytes);\n'
        '        if (result != VK_SUCCESS) return fail("native-upload-buffer-uma-flush", result);\n'
        '        b.state = {VK_IMAGE_LAYOUT_UNDEFINED, VK_PIPELINE_STAGE_VERTEX_INPUT_BIT,\n'
        '                   VK_PIPELINE_STAGE_VERTEX_INPUT_BIT, VK_PIPELINE_STAGE_VERTEX_INPUT_BIT,\n'
        '                   0, VK_ACCESS_VERTEX_ATTRIBUTE_READ_BIT | VK_ACCESS_INDEX_READ_BIT};\n'
        '        b.version = u.version;\n'
        '        b.last_use = state_->batch.sequence;\n'
        '        ++state_->uma_ring_hits;\n'
        '        uma_written = true;\n'
        '      } else if (b.ring.size() < 3) {\n'
        '        std::shared_ptr<VmaBuffer> fresh;\n'
        '        VkResult fr = CreateBuffer(state_->vulkan->allocator, u.bytes,\n'
        '                                   VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | VK_BUFFER_USAGE_INDEX_BUFFER_BIT |\n'
        '                                       VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT,\n'
        '                                   VMA_ALLOCATION_CREATE_HOST_ACCESS_SEQUENTIAL_WRITE_BIT, fresh);\n'
        '        if (fr == VK_SUCCESS && fresh && fresh->mapped) {\n'
        '          b.ring.push_back({std::move(b.buffer), b.last_use, b.state});\n'
        '          b.buffer = std::move(fresh);\n'
        '          std::memcpy(b.buffer->mapped, u.ranges[0].second.data(), u.bytes);\n'
        '          result = vmaFlushAllocation(state_->vulkan->allocator, b.buffer->allocation, 0, u.bytes);\n'
        '          if (result != VK_SUCCESS) return fail("native-upload-buffer-uma-flush", result);\n'
        '          b.state = {VK_IMAGE_LAYOUT_UNDEFINED, VK_PIPELINE_STAGE_VERTEX_INPUT_BIT,\n'
        '                     VK_PIPELINE_STAGE_VERTEX_INPUT_BIT, VK_PIPELINE_STAGE_VERTEX_INPUT_BIT,\n'
        '                     0, VK_ACCESS_VERTEX_ATTRIBUTE_READ_BIT | VK_ACCESS_INDEX_READ_BIT};\n'
        '          b.version = u.version;\n'
        '          b.last_use = state_->batch.sequence;\n'
        '          ++state_->uma_ring_hits;\n'
        '          uma_written = true;\n'
        '        }\n'
        '      }\n'
        '    }\n'
        '    if (!uma_written) {\n'
        '      ++state_->uma_staging_fallbacks;\n'
        '      State::UploadPage* page = nullptr;\n'
        '      VkDeviceSize page_offset = 0;\n'
        '      if (!state_->Upload(range_bytes, page, page_offset, result)) return fail("native-upload-buffer-page", result);\n'
        '      std::vector<VkBufferCopy> copies;\n'
        '      copies.reserve(u.ranges.size());\n'
        '      VkDeviceSize at = page_offset;\n'
        '      for (const auto& [offset, data] : u.ranges) {\n'
        '        std::memcpy(page->buffer->mapped + at, data.data(), data.size());\n'
        '        copies.push_back({at, offset, data.size()});\n'
        '        at += data.size();\n'
        '      }\n'
        '      const VkCommandBuffer commands = state_->Commands();\n'
        '      Transition(commands, b.buffer->buffer, b.state, kBufferCopyDest);\n'
        '      vkCmdCopyBuffer(commands, page->buffer->buffer, b.buffer->buffer, uint32_t(copies.size()), copies.data());\n'
        '      Transition(commands, b.buffer->buffer, b.state, kBufferDraw);\n'
        '      b.version = u.version;\n'
        '      b.last_use = state_->batch.sequence;\n'
        '    }\n'
        '    const uint64_t uma_tot = state_->uma_direct_hits + state_->uma_ring_hits + state_->uma_staging_fallbacks;\n'
        '    if (uma_tot == 200 || (uma_tot % 2000) == 0) {\n'
        '      std::fprintf(stderr, "[ios_uma_buf] direct=%llu ring=%llu staging=%llu\\n",\n'
        '                   (unsigned long long)state_->uma_direct_hits,\n'
        '                   (unsigned long long)state_->uma_ring_hits,\n'
        '                   (unsigned long long)state_->uma_staging_fallbacks);\n'
        '    }\n'
        '  }\n'
        '#else\n'
        '  State::UploadPage* page = nullptr;\n'
        '  VkDeviceSize page_offset = 0;\n'
        '  if (!state_->Upload(range_bytes, page, page_offset, result)) return fail("native-upload-buffer-page", result);\n'
        '  std::vector<VkBufferCopy> copies;\n'
        '  copies.reserve(u.ranges.size());\n'
        '  VkDeviceSize at = page_offset;\n'
        '  for (const auto& [offset, data] : u.ranges) {\n'
        '    std::memcpy(page->buffer->mapped + at, data.data(), data.size());\n'
        '    copies.push_back({at, offset, data.size()});\n'
        '    at += data.size();\n'
        '  }\n'
        '  const VkCommandBuffer commands = state_->Commands();\n'
        '  Transition(commands, b.buffer->buffer, b.state, kBufferCopyDest);\n'
        '  vkCmdCopyBuffer(commands, page->buffer->buffer, b.buffer->buffer, uint32_t(copies.size()), copies.data());\n'
        '  Transition(commands, b.buffer->buffer, b.state, kBufferDraw);\n'
        '  b.version = u.version;\n'
        '  b.last_use = state_->batch.sequence;\n'
        '#endif',
        'backend.cpp::UploadBuffer_uma_ring',
    )
    t = _sub_exact(
        t,
        '  const uint64_t completed = state_->completion->Completed();\n'
        '  const uint64_t last_use = it->second.last_use;\n'
        '  const bool in_flight = state_->InFlight(last_use);\n'
        '  if (in_flight) {\n'
        '    state_->retired_buffers.push_back(std::move(it->second));',
        '  const uint64_t completed = state_->completion->Completed();\n'
        '  uint64_t last_use = it->second.last_use;\n'
        '  for (const auto& sl : it->second.ring) last_use = std::max(last_use, sl.last_use);\n'
        '  it->second.last_use = last_use;\n'
        '  const bool in_flight = state_->InFlight(last_use);\n'
        '  if (in_flight) {\n'
        '    state_->retired_buffers.push_back(std::move(it->second));',
        'backend.cpp::ReleaseBuffer_ring_retire',
    )
    t = _sub_exact(
        t,
        '    std::vector<std::shared_ptr<void>> retained;',
        '    std::vector<std::shared_ptr<void>> retained;\n'
        '    const void* last_retained_pipeline = nullptr;',
        'backend.cpp::Batch_last_retained_pipeline',
    )
    t = _sub_exact(
        t,
        '    VkFence presented{};  // Signaled by the image\'s present; with present_fences only.\n'
        '    bool pending = false;\n'
        '  };\n'
        '  std::vector<BackImage> back_images;',
        '    VkFence presented{};  // Signaled by the image\'s present; with present_fences only.\n'
        '    bool pending = false;\n'
        '    uint64_t present_seq = 0;\n'
        '  };\n'
        '  uint64_t next_present_seq = 0;\n'
        '  std::vector<BackImage> back_images;',
        'backend.cpp::BackImage_present_seq',
    )
    staged['backend.cpp'] = (vk / 'backend.cpp', 'VK_TBDR_UMA_BACKEND_V5', hdr + t)

    # All 7 succeeded in memory — commit atomically and post-verify every marker!
    for fn, (dst, tag, content) in staged.items():
        marker = make_marker(tag)
        dst.write_text(f'{marker}\n{content}', encoding='utf-8')
        written = dst.read_text(encoding='utf-8')
        if marker not in written:
            raise RuntimeError(f'[PATCH][FATAL] Post-write verification failed for {dst}')
        print(f'[PATCH][OK] {dst.name} ({tag}) [ATOMIC]', flush=True)



def hook_ios_metal_backend(root: Path, pc: Path):
    """Installs native Apple Metal 3 backend (backend_metal.mm) alongside Vulkan fallback."""
    src = root / 'backend_metal.mm'
    if not src.is_file():
        print('[PATCH][WARN] backend_metal.mm not found, skipping native Metal backend', flush=True)
        return
    dst_dir = pc / 'app/src/gpu/backend/metal'
    dst_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dst_dir / 'backend_metal.mm')
    print('[PATCH][OK] Copied backend_metal.mm -> app/src/gpu/backend/metal/', flush=True)
    for rel in ('app/src/gpu/backend/pipeline_keys.h', 'app/src/gpu/backend/vulkan/graphics.h'):
        fp = pc / rel
        if fp.is_file():
            for idx, ln in enumerate(fp.read_text(encoding='utf-8', errors='replace').splitlines(), 1):
                if re.search(r'depth[Bb]ias|slope|depthClamp|w\[10\]|w\[19\]|w\[20\]|depth_bias|polygonMode|frontFace|cullMode', ln):
                    print(f'[PATCH][BIAS-AUDIT] {rel}:L{idx}: {ln.strip()[:160]}', flush=True)

    # 1. Declare CreateMetalBackend in app/src/gpu/backend/backend.h
    backend_h = pc / 'app/src/gpu/backend/backend.h'
    def patch_backend_h(text: str) -> str:
        needle = 'std::unique_ptr<Backend> CreateVulkanBackend(std::shared_ptr<FailureChannel> failures);'
        if needle not in text:
            raise RuntimeError('[PATCH][FATAL] Anchor miss in backend.h')
        return text.replace(
            needle,
            needle + '\n'
            '#if defined(NARUTORISE_NATIVE_METAL)\n'
            'std::unique_ptr<Backend> CreateMetalBackend(std::shared_ptr<FailureChannel> failures);\n'
            '#endif',
            1,
        )
    patch_file(backend_h, patch_backend_h, tag='METAL_BACKEND_H_V1')

    # 2. Route engine.cpp to CreateMetalBackend by default on iOS (NARUTO_IOS_BACKEND=vulkan falls back to Vulkan)
    engine_cpp = pc / 'app/src/gpu/backend/engine.cpp'
    def patch_engine_cpp(text: str) -> str:
        needle = '    if (mode.api == GraphicsApi::kVulkan) backend_ = CreateVulkanBackend(failures_);'
        if needle not in text:
            raise RuntimeError('[PATCH][FATAL] Anchor miss in engine.cpp')
        hdr = '#include <cstdlib>\n#include <string_view>\n'
        repl = (
            '    if (mode.api == GraphicsApi::kVulkan) {\n'
            '#if defined(NARUTORISE_NATIVE_METAL)\n'
            '      const char* env_be = std::getenv("NARUTO_IOS_BACKEND");\n'
            '      if (!env_be || std::string_view(env_be) != "vulkan") {\n'
            '        backend_ = CreateMetalBackend(failures_);\n'
            '      } else {\n'
            '        backend_ = CreateVulkanBackend(failures_);\n'
            '      }\n'
            '#else\n'
            '      backend_ = CreateVulkanBackend(failures_);\n'
            '#endif\n'
            '    }'
        )
        return hdr + text.replace(needle, repl, 1)
    patch_file(engine_cpp, patch_engine_cpp, tag='METAL_ENGINE_CPP_V1')

    # 3. Compile backend_metal.mm with ARC & link Metal + MetalFX on iOS in app/CMakeLists.txt
    cmakelists = pc / 'app/CMakeLists.txt'
    def patch_cmake_metal(text: str) -> str:
        if 'src/gpu/backend/metal/backend_metal.mm' in text:
            return text
        return (
            text + '\n'
            'if(IOS)\n'
            '    enable_language(OBJCXX)\n'
            '    target_sources(narutorise PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src/gpu/backend/metal/backend_metal.mm")\n'
            '    set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/src/gpu/backend/metal/backend_metal.mm" PROPERTIES COMPILE_OPTIONS "-fobjc-arc")\n'
            '    target_compile_definitions(narutorise PRIVATE NARUTORISE_NATIVE_METAL=1)\n'
            '    target_link_libraries(narutorise PRIVATE "-framework Metal" "-framework MetalFX" "-framework QuartzCore" "-framework Foundation" "-framework UIKit")\n'
            'endif()\n'
        )
    patch_file(cmakelists, patch_cmake_metal, tag='METAL_CMAKE_V1', is_cmake=True)




def patch_ios_menu_polish(pc: Path):
    """Polishes the upstream RmlUi launcher menu for iPhone (Option 2, v13.2 FINAL):
    - Safely hides the useless QUIT button (display:none in RML/RCSS, never removing DOM nodes so C++ GetElementById stays safe)
    - Replaces desktop keyboard prompts (Enter Confirm / Arrows Navigate) and version badge (v0.4.0-beta)
      while explicitly excluding key-binding/key-name mapping C++ files
    - Uses a dedicated C++ raw-string tokenizer so multi-literal C++ files can NEVER be corrupted
    - Never overrides `body` background-color so transparent HUD/toast overlays over 3D gameplay stay 100% transparent
    """
    app_dir = pc / 'app'
    if not app_dir.is_dir():
        return

    discovered_quit_ids: set[str] = {
        'quit', 'btn-quit', 'quit-btn', 'quit-button', 'quit_button', 'menu-quit', 'action-quit',
    }
    excluded_label_files = {
        'key_names.cpp', 'key_names.h', 'key_bindings.cpp', 'key_bindings.h',
        'controls_text.cpp', 'controls_text.h', 'shortcut.cpp', 'shortcut.h',
        'pad_input.cpp', 'pad_input.h', 'input_gate.cpp', 'input_gate.h',
    }
    touched_files = 0

    def _inject_style_safe(tag: str, attrs: str, style_decl: str) -> str:
        """Safely injects CSS into a start or self-closing (<tag ... />) XML/RML tag."""
        stripped = attrs.rstrip()
        self_closing = stripped.endswith('/')
        body = stripped[:-1].rstrip() if self_closing else attrs
        if re.search(r'\bstyle\s*=\s*["\']', body, re.IGNORECASE):
            new_body = re.sub(
                r'(\bstyle\s*=\s*["\'])',
                rf'\1{style_decl} ',
                body,
                count=1,
                flags=re.IGNORECASE,
            )
        else:
            new_body = body + f' style="{style_decl}"'
        return f'<{tag}{new_body} />' if self_closing else f'<{tag}{new_body}>'

    def _insert_rml_marker_safe(text: str, marker: str) -> str:
        """Inserts an XML comment marker strictly inside the root element (never before <?xml> or <rml>)."""
        if marker in text:
            return text
        for pat in (r'<rml\b[^>]*>', r'<template\b[^>]*>', r'<body\b[^>]*>'):
            m_root = re.search(pat, text, flags=re.IGNORECASE)
            if m_root:
                pos_ins = m_root.end()
                return text[:pos_ins] + f'\n<!-- {marker} -->' + text[pos_ins:]
        m_close = re.search(r'</(?:body|rml|template)\s*>', text, flags=re.IGNORECASE)
        if m_close:
            pos_ins = m_close.start()
            return text[:pos_ins] + f'<!-- {marker} -->\n' + text[pos_ins:]
        return text

    def _validate_rml_output(text: str, label: str) -> None:
        """Fails fast in CI if any patched .rml file contains malformed XML/RML syntax."""
        if re.search(r'/\s+style\s*=', text):
            raise RuntimeError(f'[PATCH][FATAL] Malformed self-closing tag with trailing style in {label}')
        m_decl = re.search(r'<\?xml\b', text, flags=re.IGNORECASE)
        if m_decl and text[:m_decl.start()].strip():
            raise RuntimeError(f'[PATCH][FATAL] Non-whitespace before <?xml declaration in {label}')
        m_rml = re.search(r'<rml\b', text, flags=re.IGNORECASE)
        if m_rml and '<!-- NARUTO_IOS_A19_' in text[:m_rml.start()]:
            raise RuntimeError(f'[PATCH][FATAL] Marker comment placed before <rml> in {label}')

    def _inject_display_none_on_quit_tags(text: str) -> tuple[str, bool]:
        changed = False
        tag_re = re.compile(r'<([a-zA-Z][a-zA-Z0-9_-]*)([^<>]{0,400})>')

        def repl(m: re.Match) -> str:
            nonlocal changed
            tag, attrs = m.group(1), m.group(2)
            if tag.lower() not in ('button', 'div', 'li', 'span', 'a', 'input'):
                return m.group(0)
            id_m = re.search(r'\bid\s*=\s*["\']([^"\']*quit[^"\']*)["\']', attrs, re.IGNORECASE)
            act_m = re.search(r'\b(?:data-[a-z0-9_-]+|name|class)\s*=\s*["\'][^"\']*\bquit\b[^"\']*["\']', attrs, re.IGNORECASE)
            if not (id_m or act_m):
                return m.group(0)
            if id_m:
                discovered_quit_ids.add(id_m.group(1).strip())
            if 'display: none' in attrs or 'display:none' in attrs:
                return m.group(0)
            changed = True
            return _inject_style_safe(tag, attrs, 'display: none;')

        out = tag_re.sub(repl, text)
        return out, changed

    def _replace_pc_hints_and_version(text: str, is_cpp: bool, filename: str) -> tuple[str, bool]:
        changed = False
        pairs = [
            ('Enter Confirm', 'Tap / A Confirm'),
            ('Arrows Navigate', 'Touch / Pad Navigate'),
            ('v0.4.0-beta', 'A19 Metal 3 • iOS'),
        ]
        if is_cpp:
            if filename.lower() not in excluded_label_files:
                pairs.extend([
                    ('"Enter"', '"Tap / A"'),
                    ('"Arrows"', '"Touch / Pad"'),
                    ('"Arrow Keys"', '"Touch / Pad"'),
                ])
        else:
            pairs.extend([
                ('>Enter<', '>Tap / A<'),
                ('>Arrows<', '>Touch / Pad<'),
                ('>QUIT<', '><'),
                ('>Quit<', '><'),
            ])
        out = text
        for old, new in pairs:
            if old in out:
                out = out.replace(old, new)
                changed = True
        return out, changed

    def _build_ios_rcss(unit: str) -> str:
        quit_selectors = ', '.join(f'#{qid}' for qid in sorted(discovered_quit_ids))
        return (
            '\n/* NARUTO_IOS_A19_MENU_THEME_V2 */\n'
            f'{quit_selectors}, .quit, .btn-quit, .quit-button {{\n'
            '  display: none;\n'
            '}\n'
            'button, .menu-button, .nav-button, .action-button, .primary-button {\n'
            f'  min-height: 46{unit};\n'
            f'  padding-top: 10{unit};\n'
            f'  padding-bottom: 10{unit};\n'
            f'  border-radius: 10{unit};\n'
            '}\n'
            'button:hover, button:focus, button:active, .menu-button:focus, .menu-button:hover {\n'
            '  border-color: #ff962e;\n'
            '}\n'
        )

    def _inject_rcss_into_cpp_raw_strings(text: str) -> tuple[str, bool]:
        """Safely scans individual C++ raw string literals R"delim(...)delim" without ever spanning across literals."""
        if 'NARUTO_IOS_A19_MENU_THEME_V2' in text:
            return text, False
        start_re = re.compile(r'R"([A-Za-z0-9_]{0,16})\(')
        out_chunks: list[str] = []
        pos = 0
        changed = False
        n = len(text)
        while pos < n:
            m = start_re.search(text, pos)
            if not m:
                out_chunks.append(text[pos:])
                break
            delim = m.group(1)
            body_start = m.end()
            close_tok = f'){delim}"'
            close_idx = text.find(close_tok, body_start)
            if close_idx == -1:
                out_chunks.append(text[pos:])
                break
            body = text[body_start:close_idx]
            looks_like_rcss = (
                '{' in body and '}' in body
                and any(k in body for k in ('font-family:', 'background-color:', 'border-radius:', 'padding-top:'))
                and '<rml' not in body.lower()
                and '<body' not in body.lower()
            )
            out_chunks.append(text[pos:body_start])
            if looks_like_rcss and not changed:
                unit = 'dp' if re.search(r'\b\d+dp\b', body) else 'px'
                out_chunks.append(body + _build_ios_rcss(unit))
                changed = True
            else:
                out_chunks.append(body)
            out_chunks.append(close_tok)
            pos = close_idx + len(close_tok)
        return ''.join(out_chunks), changed

    # 1. Process standalone .rml files under app/
    for rml in sorted(app_dir.rglob('*.rml')):
        if any(part in ('generated', 'third_party', 'thirdparty', '.git') for part in rml.parts):
            continue
        raw = rml.read_text(encoding='utf-8', errors='replace')
        if 'NARUTO_IOS_A19_MENU_RML_V2' in raw:
            continue
        updated, c1 = _inject_display_none_on_quit_tags(raw)
        updated, c2 = _replace_pc_hints_and_version(updated, is_cpp=False, filename=rml.name)
        if c1 or c2:
            updated = _insert_rml_marker_safe(updated, 'NARUTO_IOS_A19_MENU_RML_V2')
            _validate_rml_output(updated, str(rml.relative_to(app_dir)))
            rml.write_text(updated, encoding='utf-8')
            touched_files += 1
            print(f'[PATCH][MENU][OK] {rml.relative_to(app_dir)} (quit_hide={c1}, labels={c2})', flush=True)

    # 2. Process menu C++ / header files (embedded RML/RCSS, localization, hints, version)
    menu_dir = app_dir / 'src/menu'
    if menu_dir.is_dir():
        for src in sorted(menu_dir.rglob('*')):
            if not src.is_file() or src.suffix.lower() not in ('.cpp', '.h', '.hpp', '.inc'):
                continue
            raw = src.read_text(encoding='utf-8', errors='replace')
            if 'NARUTO_IOS_A19_MENU_SRC_V2' in raw:
                continue
            updated, c1 = _inject_display_none_on_quit_tags(raw)
            updated, c2 = _replace_pc_hints_and_version(updated, is_cpp=True, filename=src.name)
            updated, c3 = _inject_rcss_into_cpp_raw_strings(updated)
            if c1 or c2 or c3:
                src.write_text('/* NARUTO_IOS_A19_MENU_SRC_V2 */\n' + updated, encoding='utf-8')
                touched_files += 1
                print(f'[PATCH][MENU][OK] {src.relative_to(app_dir)} (quit={c1}, labels={c2}, rcss={c3})', flush=True)

    # 3. Process standalone .rcss files under app/
    for rcss in sorted(app_dir.rglob('*.rcss')):
        if any(part in ('generated', 'third_party', 'thirdparty', '.git') for part in rcss.parts):
            continue
        raw = rcss.read_text(encoding='utf-8', errors='replace')
        if 'NARUTO_IOS_A19_MENU_THEME_V2' in raw:
            continue
        unit = 'dp' if re.search(r'\b\d+dp\b', raw) else 'px'
        rcss.write_text(raw + _build_ios_rcss(unit), encoding='utf-8')
        touched_files += 1
        print(f'[PATCH][MENU][OK] {rcss.relative_to(app_dir)} (unit={unit})', flush=True)

    print(f'[PATCH][MENU] iOS menu polish complete (touched {touched_files} file(s), quit_ids={sorted(discovered_quit_ids)})', flush=True)


def patch_ios_skip_sentry_and_clean_advanced(pc: Path):
    """1) Completely disables the first-launch Sentry crash-reporting consent modal on iOS.
    2) Auto-discovers & removes the 'COMPILING N SHADERS' bottom-left toast/indicator:
       - Finds exact row ID & GameConfig::member in settings.cpp / localization files
       - Forces its GameConfig bool to false by default AND overrides any saved true on TOML load
       - Cuts the row out of Settings (case-insensitive + auto-discovered IDs)
       - Hides any matching RmlUi toast/bar/compiling element in RML & RCSS (standalone + embedded)
    3) Removes desktop/redundant rows from Settings (Advanced tab)."""
    app_dir = pc / 'app'
    app_src = app_dir / 'src'
    menu_dir = app_src / 'menu'
    if not menu_dir.is_dir():
        return

    # 0. Auto-discover exact TextId, Settings row ID, GameConfig member, and RML/RCSS selectors
    #    for the "COMPILING N SHADERS" overlay across the upstream source tree.
    discovered_text_ids: set[str] = set()
    discovered_row_ids: set[str] = set()
    discovered_cfg_members: set[str] = set()
    discovered_ui_ids: set[str] = {
        'shader-toast', 'shader_toast', 'shader-indicator', 'shader_indicator',
        'shader-status', 'shader_status', 'shader-progress', 'shader_progress',
        'shader-compilation', 'shader_compilation', 'shader-compile', 'shader_compile',
        'compiling-shaders', 'compiling_shaders', 'compiling-toast', 'compiling_toast',
        'compiling-banner', 'compiling_banner', 'compiling-indicator', 'compiling_indicator',
        'pipeline-toast', 'pipeline_toast', 'pipeline-status', 'pipeline_status',
        'pipeline-indicator', 'pipeline_indicator', 'pipeline-progress', 'pipeline_progress',
    }
    discovered_ui_classes: set[str] = {
        'shader-toast', 'shader_toast', 'shader-indicator', 'shader_indicator',
        'shader-status', 'shader_status', 'shader-progress', 'shader_progress',
        'shader-compilation', 'shader_compilation', 'compiling-shaders', 'compiling_shaders',
        'compiling-toast', 'compiling_toast', 'pipeline-toast', 'pipeline_toast',
    }

    def _is_shader_toast_token(s: str) -> bool:
        low = s.lower()
        if any(ex in low for ex in ('ios_', 'precompil', 'cache', 'clear', 'warm', 'async', 'skip_draw')):
            return False
        if 'compiling' in low:
            return True
        if 'shader' in low or 'pipeline' in low:
            return any(k in low for k in (
                'ind', 'compil', 'toast', 'overlay', 'hud', 'banner', 'notice',
                'status', 'progress', 'popup', 'bar', 'show', 'badge', 'counter',
                'notify', 'osd', 'activity', 'pill', 'box', 'panel', 'message', 'widget',
            ))
        return False

    # 0a. Scan menu/text files for TextId entries mentioning shader/compiling/шейдер/компил
    textid_line_re = re.compile(r'\bTextId::([A-Za-z_]\w*)\b')
    for src in iter_source_files(menu_dir):
        raw = src.read_text(encoding='utf-8', errors='replace')
        for ln in raw.splitlines():
            low = ln.lower()
            if any(k in low for k in ('compiling', 'shader', 'шейдер', 'компил')):
                if not any(ex in low for ex in ('precompil', 'cache', 'clear', 'ios_')):
                    for m in textid_line_re.finditer(ln):
                        discovered_text_ids.add(m.group(1))

    # 0b. Scan individual C++ statements in settings.cpp (never sliding windows that bleed into neighbor rows!)
    settings_cpp = menu_dir / 'settings.cpp'
    if settings_cpp.is_file():
        sraw = settings_cpp.read_text(encoding='utf-8', errors='replace')
        chunks = [m.group(0) for m in re.finditer(r'[^;{}]+;', sraw)]
        for stmt in chunks:
            low_stmt = stmt.lower()
            if 'ios_' in low_stmt:
                continue
            hit = _is_shader_toast_token(stmt)
            if not hit and discovered_text_ids:
                for tid in discovered_text_ids:
                    if f'TextId::{tid}' in stmt:
                        hit = True
                        break
            if not hit:
                continue
            m_id = re.search(r'"([A-Za-z0-9_.-]+)"', stmt)
            if m_id and _is_shader_toast_token(m_id.group(1)):
                discovered_row_ids.add(m_id.group(1))
            for m_mem in re.finditer(r'&GameConfig::([A-Za-z_]\w*)', stmt):
                if _is_shader_toast_token(m_mem.group(1)):
                    discovered_cfg_members.add(m_mem.group(1))

    # 0c. Scan RML/RCSS/C++ for "COMPILING" + "SHADER" UI element IDs and classes
    id_attr_re = re.compile(r'\bid\s*=\s*["\']([A-Za-z0-9_-]+)["\']')
    cls_attr_re = re.compile(r'\bclass\s*=\s*["\']([^"\']+)["\']')
    css_sel_re = re.compile(r'([#.])([A-Za-z][A-Za-z0-9_-]{2,})')
    for fpath in sorted(app_dir.rglob('*')):
        if not fpath.is_file() or fpath.suffix.lower() not in ('.rml', '.rcss', '.cpp', '.h', '.hpp', '.inc'):
            continue
        if any(part in ('generated', 'third_party', 'thirdparty', '.git') for part in fpath.parts):
            continue
        raw = fpath.read_text(encoding='utf-8', errors='replace')
        low_raw = raw.lower()
        has_compiling_shader = ('compiling' in low_raw and 'shader' in low_raw)
        if has_compiling_shader:
            print(f'[PATCH][SHADER_TOAST][AUDIT] Found compiling+shader reference in {fpath.relative_to(pc)}', flush=True)
            for m_ge in re.finditer(r'GetElementById\s*\(\s*"([A-Za-z0-9_-]+)"\s*\)', raw):
                eid = m_ge.group(1)
                if _is_shader_toast_token(eid):
                    discovered_ui_ids.add(eid)
        if not (has_compiling_shader or 'shader' in fpath.name.lower() or 'toast' in fpath.name.lower() or fpath.suffix.lower() in ('.rml', '.rcss')):
            continue
        for m in id_attr_re.finditer(raw):
            if _is_shader_toast_token(m.group(1)):
                discovered_ui_ids.add(m.group(1))
        for m in cls_attr_re.finditer(raw):
            for c in m.group(1).split():
                if _is_shader_toast_token(c):
                    discovered_ui_classes.add(c)
        for m in css_sel_re.finditer(raw):
            kind, name = m.group(1), m.group(2)
            if _is_shader_toast_token(name):
                if kind == '#':
                    discovered_ui_ids.add(name)
                else:
                    discovered_ui_classes.add(name)

    print(
        f'[PATCH][SHADER_TOAST] Discovered row_ids={sorted(discovered_row_ids)}, '
        f'cfg_members={sorted(discovered_cfg_members)}, text_ids={sorted(discovered_text_ids)}',
        flush=True,
    )

    # A. Hide Sentry modal & shader-compiling toast selectors in standalone & embedded RCSS
    ui_hide_selectors = (
        ['#sentry-prompt', '#sentry-modal', '#crash-report-prompt', '#crash-consent',
         '.sentry-prompt', '.crash-report-modal', '.consent-modal']
        + [f'#{x}' for x in sorted(discovered_ui_ids)]
        + [f'.{x}' for x in sorted(discovered_ui_classes)]
    )
    hide_rcss_block = (
        '\n/* NARUTO_IOS_A19_NO_SENTRY_AND_SHADER_TOAST_V2 */\n'
        + ', '.join(ui_hide_selectors) + ' {\n'
        '  display: none;\n'
        '  visibility: hidden;\n'
        '  opacity: 0;\n'
        '}\n'
    )

    for rcss in sorted(app_dir.rglob('*.rcss')):
        if any(part in ('generated', 'third_party', 'thirdparty', '.git') for part in rcss.parts):
            continue
        raw = rcss.read_text(encoding='utf-8', errors='replace')
        if 'NARUTO_IOS_A19_NO_SENTRY_AND_SHADER_TOAST_V2' in raw:
            continue
        rcss.write_text(raw + hide_rcss_block, encoding='utf-8')

    # Also inject into embedded RCSS raw strings inside app/src/menu/ and app/src/ui/
    raw_str_start_re = re.compile(r'R"([A-Za-z0-9_]{0,16})\(')
    for src in iter_source_files(app_src):
        if src.suffix.lower() not in ('.cpp', '.h', '.hpp', '.inc'):
            continue
        raw = src.read_text(encoding='utf-8', errors='replace')
        if 'NARUTO_IOS_A19_NO_SENTRY_AND_SHADER_TOAST_V2' in raw or 'R"' not in raw:
            continue
        out_chunks: list[str] = []
        pos = 0
        changed_rcss = False
        n = len(raw)
        while pos < n:
            m = raw_str_start_re.search(raw, pos)
            if not m:
                out_chunks.append(raw[pos:])
                break
            delim = m.group(1)
            body_start = m.end()
            close_tok = f'){delim}"'
            close_idx = raw.find(close_tok, body_start)
            if close_idx == -1:
                out_chunks.append(raw[pos:])
                break
            body = raw[body_start:close_idx]
            looks_rcss = (
                '{' in body and '}' in body
                and any(k in body for k in ('font-family:', 'background-color:', 'border-radius:', 'position:'))
                and '<rml' not in body.lower() and '<body' not in body.lower()
            )
            out_chunks.append(raw[pos:body_start])
            if looks_rcss:
                out_chunks.append(body + hide_rcss_block)
                changed_rcss = True
            else:
                out_chunks.append(body)
            out_chunks.append(close_tok)
            pos = close_idx + len(close_tok)
        if changed_rcss:
            src.write_text(''.join(out_chunks), encoding='utf-8')
            print(f'[PATCH][SHADER_TOAST][RCSS] Hidden in embedded RCSS: {src.relative_to(pc)}', flush=True)

    # Also inject inline style="display: none; visibility: hidden;" on matching tags in .rml files
    rml_tag_re = re.compile(r'<([a-zA-Z][a-zA-Z0-9_-]*)([^<>]{0,400})>')
    for rml in sorted(app_dir.rglob('*.rml')):
        if any(part in ('generated', 'third_party', 'thirdparty', '.git') for part in rml.parts):
            continue
        raw = rml.read_text(encoding='utf-8', errors='replace')
        if 'NARUTO_IOS_A19_NO_SHADER_TOAST_RML' in raw:
            continue
        changed_rml = False
        def _hide_rml_tag(m: re.Match) -> str:
            nonlocal changed_rml
            tag, attrs = m.group(1), m.group(2)
            if tag.lower() not in ('div', 'span', 'p', 'section', 'aside', 'panel', 'progress'):
                return m.group(0)
            id_m = id_attr_re.search(attrs)
            cls_m = cls_attr_re.search(attrs)
            hit_tag = (id_m and (id_m.group(1) in discovered_ui_ids or _is_shader_toast_token(id_m.group(1)))) or \
                      (cls_m and any(c in discovered_ui_classes or _is_shader_toast_token(c) for c in cls_m.group(1).split()))
            if not hit_tag or 'display: none' in attrs or 'display:none' in attrs:
                return m.group(0)
            changed_rml = True
            stripped_a = attrs.rstrip()
            self_close = stripped_a.endswith('/')
            body_a = stripped_a[:-1].rstrip() if self_close else attrs
            if re.search(r'\bstyle\s*=\s*["\']', body_a, re.IGNORECASE):
                new_body = re.sub(r'(\bstyle\s*=\s*["\'])', r'\1display: none; visibility: hidden; ', body_a, count=1, flags=re.IGNORECASE)
            else:
                new_body = body_a + ' style="display: none; visibility: hidden;"'
            return f'<{tag}{new_body} />' if self_close else f'<{tag}{new_body}>'
        updated_rml = rml_tag_re.sub(_hide_rml_tag, raw)
        if changed_rml:
            inserted_marker = False
            for pat in (r'<rml\b[^>]*>', r'<template\b[^>]*>', r'<body\b[^>]*>'):
                m_root = re.search(pat, updated_rml, flags=re.IGNORECASE)
                if m_root:
                    pos_ins = m_root.end()
                    updated_rml = (
                        updated_rml[:pos_ins]
                        + '\n<!-- NARUTO_IOS_A19_NO_SHADER_TOAST_RML -->'
                        + updated_rml[pos_ins:]
                    )
                    inserted_marker = True
                    break
            if not inserted_marker:
                m_close = re.search(r'</(?:body|rml|template)\s*>', updated_rml, flags=re.IGNORECASE)
                if m_close:
                    pos_ins = m_close.start()
                    updated_rml = updated_rml[:pos_ins] + '<!-- NARUTO_IOS_A19_NO_SHADER_TOAST_RML -->\n' + updated_rml[pos_ins:]
            if re.search(r'/\s+style\s*=', updated_rml):
                raise RuntimeError(f'[PATCH][FATAL] Malformed self-closing tag in {rml.relative_to(pc)}')
            m_decl = re.search(r'<\?xml\b', updated_rml, flags=re.IGNORECASE)
            if m_decl and updated_rml[:m_decl.start()].strip():
                raise RuntimeError(f'[PATCH][FATAL] Non-whitespace before <?xml in {rml.relative_to(pc)}')
            rml.write_text(updated_rml, encoding='utf-8')
            print(f'[PATCH][SHADER_TOAST][RML] Hidden in {rml.relative_to(pc)}', flush=True)

    # B. Short-circuit Sentry prompt functions, force shader toast GameConfig default OFF,
    #    AND override any TOML/config load assignment to false on iOS!
    sentry_fn_re = re.compile(
        r'(^[ \t]*(?:void|bool)\s+(?:[A-Za-z_]\w*::)?(?:Show|Open|MaybeShow|Needs|ShouldShow|Prompt)[A-Za-z0-9_]*(?:Sentry|CrashReport|Consent)[A-Za-z0-9_]*\s*\([^;{}]*\)\s*(?:const\s*)?\{)',
        re.MULTILINE,
    )
    shader_ind_def_re = re.compile(
        r'(bool\s+[A-Za-z0-9_]*(?:shader|pipeline|compil)[A-Za-z0-9_]*(?:indicator|overlay|hud|banner|toast|notice|compile|progress|status|popup|bar|show|badge|osd|activity)[A-Za-z0-9_]*\s*(?:=\s*|\{\s*))true(\s*\}?\s*;)',
        re.IGNORECASE,
    )
    sentry_asked_def_re = re.compile(
        r'(bool\s+[A-Za-z0-9_]*(?:sentry|crash)[A-Za-z0-9_]*(?:prompted|asked|decided|seen|acknowledged)[A-Za-z0-9_]*\s*(?:=\s*|\{\s*))false(\s*\}?\s*;)',
        re.IGNORECASE,
    )
    exact_member_def_res = [
        re.compile(rf'(bool\s+{re.escape(mem)}\s*(?:=\s*|\{{\s*))true(\s*\}}?\s*;)')
        for mem in sorted(discovered_cfg_members)
    ]
    exact_member_assign_res = [
        re.compile(rf'(\b[A-Za-z_]\w*(?:\.|->){re.escape(mem)}\s*=\s*)([^;\n]+)(;)')
        for mem in sorted(discovered_cfg_members)
    ]
    exact_member_refcall_res = [
        re.compile(rf'(\b(?:Read|Load|Get|Parse|Assign)[A-Za-z0-9_]*\s*\([^;\n]*?(\b[A-Za-z_]\w*(?:\.|->){re.escape(mem)})\s*\)\s*;)')
        for mem in sorted(discovered_cfg_members)
    ]

    for src in iter_source_files(app_src):
        if src.name in ('ios_vpad.mm', 'ios_perf_hud.mm', 'backend_metal.mm'):
            continue
        raw = src.read_text(encoding='utf-8', errors='replace')
        if 'NARUTO_IOS_A19_CLEAN_CFG_V2' in raw:
            continue
        updated = re.sub(r'^/\* NARUTO_IOS_A19_CLEAN_CFG_V\d+ \*/\n', '', raw)
        ch = False
        if sentry_fn_re.search(updated):
            def _ret_sentry(m: re.Match) -> str:
                sig = m.group(1)
                ret_stmt = 'return false;' if sig.lstrip().startswith('bool ') else 'return;'
                return f'{sig}\n#if defined(__APPLE__) && TARGET_OS_IPHONE\n  {ret_stmt}\n#endif'
            updated = sentry_fn_re.sub(_ret_sentry, updated)
            ch = True
        if shader_ind_def_re.search(updated):
            updated = shader_ind_def_re.sub(r'\1false\2', updated)
            ch = True
        if sentry_asked_def_re.search(updated):
            updated = sentry_asked_def_re.sub(r'\1true\2', updated)
            ch = True
        for mre in exact_member_def_res:
            if mre.search(updated):
                updated = mre.sub(r'\1false\2', updated)
                ch = True
        for are in exact_member_assign_res:
            if are.search(updated) and src.name != 'settings.cpp':
                def _force_false_assign(m: re.Match) -> str:
                    rhs = m.group(2).strip()
                    if rhs == 'false':
                        return m.group(0)
                    if rhs.startswith('{'):
                        return f'{m.group(1)}false{m.group(3)}'
                    return f'{m.group(1)}((void)({rhs}), false){m.group(3)}'
                updated2, n_asg = _replace_code_lines(updated, are, _force_false_assign)
                if n_asg:
                    updated = updated2
                    ch = True
        for rre in exact_member_refcall_res:
            if rre.search(updated) and src.name != 'settings.cpp':
                updated2, n_ref = _replace_code_lines(
                    updated, rre, lambda m: f'{{ {m.group(1)} {m.group(2)} = false; }}'
                )
                if n_ref:
                    updated = updated2
                    ch = True
        # Also if a file renders "COMPILING ... SHADERS" text, force any bool should_show/show_... default or return false?
        # Handled cleanly above via GameConfig::<member> = false AND RCSS/RML display:none; visibility:hidden; opacity:0!
        if ch and updated != raw:
            hdr = '' if 'TargetConditionals.h' in updated else '#include <TargetConditionals.h>\n'
            src.write_text('/* NARUTO_IOS_A19_CLEAN_CFG_V2 */\n' + hdr + updated, encoding='utf-8')
            print(f'[PATCH][CLEAN][OK] {src.relative_to(pc)}', flush=True)

    # C. Filter removed rows out of settings.cpp on iOS (case-insensitive + auto-discovered row IDs!)
    if settings_cpp.is_file():
        extra_id_checks = ''.join(
            f'      if (low == "{rid.lower()}") return true;\n'
            for rid in sorted(discovered_row_ids)
        )
        def _filter_rows(text: str) -> str:
            text = re.sub(r'^/\* NARUTO_IOS_A19_IOS_FILTER_SETTINGS_ROWS_V\d+ \*/\n', '', text)
            ret_re = re.compile(r'^([ \t]*)return\s+rows\s*;', re.MULTILINE)
            if not ret_re.search(text):
                return text
            hdr = ''
            if '<string>' not in text:
                hdr += '#include <string>\n'
            if '<string_view>' not in text:
                hdr += '#include <string_view>\n'
            if '<type_traits>' not in text:
                hdr += '#include <type_traits>\n'
            if 'TargetConditionals.h' not in text:
                hdr += '#include <TargetConditionals.h>\n'
            filter_body = (
                '{\n'
                '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
                '    auto is_empty_sec = [](const auto& sec) -> bool {\n'
                '      using T = std::decay_t<decltype(sec)>;\n'
                '      if constexpr (std::is_pointer_v<T>) return sec == nullptr || sec[0] == 0;\n'
                '      else if constexpr (requires { sec.empty(); }) return sec.empty();\n'
                '      else if constexpr (requires { sec.has_value(); }) return !sec.has_value();\n'
                '      else return true;\n'
                '    };\n'
                '    auto clear_sec = [](auto& sec) {\n'
                '      using T = std::decay_t<decltype(sec)>;\n'
                '      if constexpr (std::is_pointer_v<T>) sec = nullptr;\n'
                '      else if constexpr (requires { sec.clear(); }) sec.clear();\n'
                '      else if constexpr (requires { sec.reset(); }) sec.reset();\n'
                '    };\n'
                '    auto is_removed_ios_row = [](const auto& raw_id) -> bool {\n'
                '      using IdT = std::decay_t<decltype(raw_id)>;\n'
                '      std::string_view id;\n'
                '      if constexpr (std::is_pointer_v<IdT>) {\n'
                '        if (!raw_id) return false;\n'
                '        id = std::string_view(raw_id);\n'
                '      } else {\n'
                '        id = std::string_view(raw_id);\n'
                '      }\n'
                '      std::string low;\n'
                '      low.reserve(id.size());\n'
                '      for (char ch : id) low.push_back((ch >= \'A\' && ch <= \'Z\') ? char(ch - \'A\' + \'a\') : ch);\n'
                '      if (low.rfind("ios_", 0) == 0) return false;\n'
                + extra_id_checks +
                '      auto has = [&](std::string_view sub) { return low.find(sub) != std::string::npos; };\n'
                '      if (has("limit") || has("cap") || has("rate") || has("max_fps") || has("target_fps")) return false;\n'
                '      const bool is_fps_counter = (low == "fps" || has("show_fps") || has("fps_counter") ||\n'
                '                                   has("fps_overlay") || has("fps_hud") || has("fps_display") || has("fps_meter"));\n'
                '      const bool is_shader_toast_word = has("ind") || has("compil") || has("toast") || has("overlay") ||\n'
                '                                        has("hud") || has("notice") || has("status") || has("progress") ||\n'
                '                                        has("popup") || has("banner") || has("bar") || has("show") ||\n'
                '                                        has("badge") || has("counter") || has("notify") || has("osd") || has("activity");\n'
                '      const bool is_shader_ind = (!has("precompil") && !has("cache") && !has("clear")) &&\n'
                '                                 (has("compiling") || ((has("shader") || has("pipeline")) && is_shader_toast_word));\n'
                '      return has("update") || has("shortcut") || has("desktop") ||\n'
                '             has("startup") || has("launch_menu") || has("show_menu") || has("menu_on") ||\n'
                '             is_fps_counter || is_shader_ind || has("triple") ||\n'
                '             has("sentry") || has("crash");\n'
                '    };\n'
                '    std::decay_t<decltype(rows)> kept;\n'
                '    kept.reserve(rows.size());\n'
                '    std::decay_t<decltype(rows.front().section)> carried_section{};\n'
                '    for (auto& row : rows) {\n'
                '      if (is_removed_ios_row(row.id)) {\n'
                '        if (!is_empty_sec(row.section) && is_empty_sec(carried_section)) carried_section = std::move(row.section);\n'
                '        continue;\n'
                '      }\n'
                '      if (!is_empty_sec(carried_section) && is_empty_sec(row.section)) {\n'
                '        row.section = std::move(carried_section);\n'
                '        clear_sec(carried_section);\n'
                '      }\n'
                '      kept.push_back(std::move(row));\n'
                '    }\n'
                '    rows = std::move(kept);\n'
                '#endif\n'
            )
            return hdr + ret_re.sub(
                lambda m: f'{m.group(1)}{filter_body}{m.group(1)}  return rows;\n{m.group(1)}}}',
                text,
            )

        patch_file(settings_cpp, _filter_rows, tag='IOS_FILTER_SETTINGS_ROWS_V3')


def patch_ios_live_fps_tick(pc: Path):
    """Syncs app/src/gpu/interpolation/tick.cpp with live iOS 30/60 FPS toggle:
    - Latches naruto_ios_get_fps_cap_mode() atomically at the start of Decide() (frame-boundary safe!)
    - In 30 FPS mode: disables Konoha 60Hz interpolation (0% transforms.cpp CPU overhead),
      paces Konoha & menus at 30 Hz, and keeps native 60 Hz 1v1 combat at 60 FPS (zero slow-motion!)
    - Exports naruto_ios_get_engine_pace_rate() for backend_metal.mm::Present()."""
    target = pc / 'app/src/gpu/interpolation/tick.cpp'
    if not target.is_file():
        print('[PATCH][SKIP] app/src/gpu/interpolation/tick.cpp not found', flush=True)
        return

    def transform(text: str) -> str:
        a_vt = '    view_time = !Enabled() || value == "0" ? 0 : value == "tick" ? 2 : 1;\n  }\n  return view_time;'
        a_decide = 'void Decide(uint8_t* base) {\n  if (decided) return;\n  decided = true;'
        a_en = '  return by_variable ? forced : (accepted ? accepted : CurrentSettings().frame_rate) > 30;'
        a_fr = '  return forced ? forced : option > 30 ? option : 60u;'
        a_pace = 'uint32_t PaceRate() {\n  const uint32_t rate = pace_rate.load();\n  return rate ? rate : FrameRate();\n}'
        if a_vt not in text or a_decide not in text or a_en not in text or a_fr not in text or a_pace not in text:
            print('[PATCH][WARN] Anchors not matched in tick.cpp (skipping live 30Hz sync)', flush=True)
            return text
        hdr = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#if TARGET_OS_IPHONE\n'
            'extern "C" __attribute__((weak)) int naruto_ios_get_fps_cap_mode(void);\n'
            '#endif\n'
            '#endif\n'
        )
        t = text.replace(
            'std::atomic<uint32_t> pace_rate{0};',
            'std::atomic<uint32_t> pace_rate{0};\n'
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            'std::atomic<uint32_t> ios_fps_cap_latched{60};\n'
            '#endif',
            1,
        )
        t = t.replace(
            a_vt,
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '    view_time = value == "0" ? 0 : value == "tick" ? 2 : 1;\n'
            '  }\n'
            '  return Enabled() ? view_time : 0;\n'
            '#else\n'
            '    view_time = !Enabled() || value == "0" ? 0 : value == "tick" ? 2 : 1;\n'
            '  }\n'
            '  return view_time;\n'
            '#endif',
            1,
        )
        t = t.replace(
            a_decide,
            a_decide + '\n'
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  if (naruto_ios_get_fps_cap_mode) {\n'
            '    ios_fps_cap_latched.store(naruto_ios_get_fps_cap_mode() == 30 ? 30u : 60u, std::memory_order_relaxed);\n'
            '  }\n'
            '#endif',
            1,
        )
        t = t.replace(
            a_en,
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  if (!by_variable && ios_fps_cap_latched.load(std::memory_order_relaxed) == 30u) return false;\n'
            '#endif\n' + a_en,
            1,
        )
        t = t.replace(
            a_fr,
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  if (!forced && ios_fps_cap_latched.load(std::memory_order_relaxed) == 30u) return 30u;\n'
            '#endif\n' + a_fr,
            1,
        )
        tail = (
            '\n#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            'extern "C" __attribute__((visibility("default"), used)) uint32_t naruto_ios_get_engine_pace_rate(void) {\n'
            '  return gpu::tick::PaceRate();\n'
            '}\n'
            '#endif\n'
        )
        return hdr + t + tail

    patch_file(target, transform, tag='IOS_LIVE_FPS_TICK_V2')


def patch_ios_native_settings(pc: Path):
    """Adds live MetalFX, FPS Meter, and Metal Performance HUD toggles directly into
    the game's native RmlUi SETTINGS -> DISPLAY tab (app/src/menu/settings.cpp)."""
    target = pc / 'app/src/menu/settings.cpp'
    if not target.is_file():
        print('[PATCH][SKIP] app/src/menu/settings.cpp not found', flush=True)
        return

    anchor = '    toggle("fullscreen", TextId::FullscreenLabel, TextId::FullscreenDescription, &GameConfig::fullscreen, false);'

    def transform(text: str) -> str:
        if anchor not in text:
            print('[PATCH][WARN] Anchor not found in settings.cpp (fullscreen toggle)', flush=True)
            return text
        hdr = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#if TARGET_OS_IPHONE\n'
            '#include <algorithm>\n'
            '#include <dlfcn.h>\n'
            '#endif\n'
            '#endif\n'
        )
        ios_rows = (
            anchor + '\n'
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '    {\n'
            '      auto ios_get = [](const char* sym, int def_val) -> int {\n'
            '        using Fn = int (*)(void);\n'
            '        if (auto fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, sym))) return fn();\n'
            '        return def_val;\n'
            '      };\n'
            '      auto ios_set = [](const char* sym, int val) {\n'
            '        using Fn = void (*)(int);\n'
            '        if (auto fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, sym))) fn(val);\n'
            '      };\n'
            '      auto add_ios_toggle = [&](const char* id, const char* label, const char* desc,\n'
            '                                const char* get_sym, const char* set_sym, int def_val, const char* section_title) {\n'
            '        const bool on = ios_get(get_sym, def_val) != 0;\n'
            '        PanelRow row{id, label, Bool(on), desc, false, false, {Text("off"), Text("on")}, on ? 1 : 0,\n'
            '            [this, id, set_sym, ios_set](int value) {\n'
            '              ios_set(set_sym, value != 0 ? 1 : 0);\n'
            '              Redraw(id);\n'
            '            }, {}};\n'
            '        if (section_title) row.section = section_title;\n'
            '        rows.push_back(std::move(row));\n'
            '      };\n'
            '      {\n'
            '        int dd_mode = std::clamp(ios_get("naruto_ios_get_draw_dist_mode", 2), 0, 3);\n'
            '        const char* dd_names[4] = {"Ultra (100%)", "High (80%)", "Med (65%)", "Low (50%)"};\n'
            '        PanelRow row{"ios_draw_dist", "Draw Distance (Konoha)", dd_names[dd_mode],\n'
            '            "Size-aware octree draw distance & smooth fade (keeps buildings/terrain/sky intact).",\n'
            '            false, false, {"Ultra (100%)", "High (80%)", "Med (65%)", "Low (50%)"}, dd_mode,\n'
            '            [this, ios_set](int value) {\n'
            '              ios_set("naruto_ios_set_draw_dist_mode", std::clamp(value, 0, 3));\n'
            '              Redraw("ios_draw_dist");\n'
            '            }, {}};\n'
            '        row.section = "Apple A19 / Metal 3";\n'
            '        rows.push_back(std::move(row));\n'
            '      }\n'
            '      {\n'
            '        int fps_idx = (ios_get("naruto_ios_get_fps_cap_mode", 60) == 30) ? 1 : 0;\n'
            '        const char* fps_names[2] = {"60 FPS", "30 FPS (Cool)"};\n'
            '        PanelRow row{"ios_fps_cap", "GPU Frame Rate Lock", fps_names[fps_idx],\n'
            '            "Switch live between 60 FPS (smooth) and 30 FPS (native Konoha tick, ~50% less heat).",\n'
            '            false, false, {"60 FPS", "30 FPS (Cool)"}, fps_idx,\n'
            '            [this, ios_set](int value) {\n'
            '              ios_set("naruto_ios_set_fps_cap_mode", (value != 0) ? 30 : 60);\n'
            '              Redraw("ios_fps_cap");\n'
            '            }, {}};\n'
            '        rows.push_back(std::move(row));\n'
            '      }\n'
            '      add_ios_toggle("ios_metalfx", "MetalFX Spatial",\n'
            '          "Optional hardware spatial upscaling (Off = fastest 1-pass bilinear).",\n'
            '          "naruto_ios_get_metalfx_enabled", "naruto_ios_set_metalfx_enabled", 0, nullptr);\n'
            '      {\n'
            '        int wide_mode = ios_get("naruto_ios_get_wide_mode", 1) ? 1 : 0;\n'
            '        const char* wide_names[2] = {"16:9", "Stretch"};\n'
            '        PanelRow row{"ios_wide", "Wide Screen (Direct Scanout)", wide_names[wide_mode],\n'
            '            "Stretch to full iPhone display without black bars (Direct Scanout).",\n'
            '            false, false, {"16:9", "Stretch"}, wide_mode,\n'
            '            [this, ios_set](int value) {\n'
            '              ios_set("naruto_ios_set_wide_mode", value ? 1 : 0);\n'
            '              Redraw("ios_wide");\n'
            '            }, {}};\n'
            '        rows.push_back(std::move(row));\n'
            '      }\n'
            '      add_ios_toggle("ios_fps_meter", "FPS Meter",\n'
            '          "Show or hide the compact bottom-center FPS counter overlay.",\n'
            '          "naruto_ios_get_fps_meter_enabled", "naruto_ios_set_fps_meter_enabled", 1, nullptr);\n'
            '      add_ios_toggle("ios_metal_hud", "Metal Performance HUD",\n'
            '          "Show or hide Apple\'s native Metal Performance HUD in the top-right corner.",\n'
            '          "naruto_ios_get_metal_hud_enabled", "naruto_ios_set_metal_hud_enabled", 0, nullptr);\n'
            '    }\n'
            '#endif'
        )
        return hdr + text.replace(anchor, ios_rows, 1)

    patch_file(target, transform, tag='IOS_NATIVE_SETTINGS_V4')




# ============================================================================
# v23.3 Apple A19 ARM64 FULL CPU Optimizations
# (Perm FZ/DN + 64-bit Heap Bitmap + 16MB Phys Pool + NEON Math Hooks +
#  16-slot Indirect Cache + APFS Case-Insensitive Saves + 12 Post-Codegen Passes)
# ============================================================================

IOS_MATH_HOOKS_CPP = r"""// Native Apple A19 ARM64 NEON & C++ hot-path hooks for Naruto: Rise of a Ninja (v23.19 FINAL).
// Covers:
//   - sub_8254EF68: #1 hottest main-thread function (4x4 BE matrix multiply in ARM64 NEON)
//   - sub_825E2838 / sub_825E2298: Open-world Konoha octree traversal loops
//   - sub_8267A970: Size-aware Konoha Draw Distance & smooth alpha fade culling (RE-verified, early-out)
// Runtime opt-out: NARUTO_IOS_MATH_HOOKS=0 / NARUTO_IOS_DRAW_DIST=0 in ios_env.txt (or Ultra in menu).
#include <TargetConditionals.h>
#if defined(__APPLE__) && TARGET_OS_IPHONE

#include <arm_neon.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <time.h>

#include <rex/hook.h>
#include <rex/ppc/context.h>
#include <rex/ppc/func.h>

extern "C" __attribute__((weak)) int naruto_ios_get_draw_dist_mode(void);

namespace {

[[gnu::always_inline]] static inline bool NarutoIosMathHooksEnabled() noexcept {
  static int s_enabled = -1;
  if (__builtin_expect(s_enabled < 0, 0)) {
    const char* v = std::getenv("NARUTO_IOS_MATH_HOOKS");
    s_enabled = (v && v[0] == '0') ? 0 : 1;
    std::fprintf(stderr, "[ios_math_hooks] v23.19 FINAL ARM64 NEON matrix/octree + DrawDistance hooks: %s\n",
                 s_enabled ? "ENABLED" : "DISABLED (NARUTO_IOS_MATH_HOOKS=0)");
  }
  return s_enabled != 0;
}

[[gnu::always_inline]] static inline int NarutoIosDrawDistPreset() noexcept {
  if (naruto_ios_get_draw_dist_mode) {
    return naruto_ios_get_draw_dist_mode();
  }
  static int s_env = -1;
  if (__builtin_expect(s_env < 0, 0)) {
    const char* v = std::getenv("NARUTO_IOS_DRAW_DIST");
    s_env = (v && v[0]) ? std::clamp<int>(int(std::strtol(v, nullptr, 10)), 0, 3) : 2;
  }
  return s_env;
}

[[gnu::always_inline]] static inline uint32_t LoadBEU32(const void* ptr) noexcept {
  uint32_t v = 0;
  std::memcpy(&v, ptr, sizeof(v));
  return __builtin_bswap32(v);
}

[[gnu::always_inline]] static inline void StoreBEU32(void* ptr, uint32_t val) noexcept {
  const uint32_t be = __builtin_bswap32(val);
  std::memcpy(ptr, &be, sizeof(be));
}

[[gnu::always_inline]] static inline float LoadBEF32(const void* ptr) noexcept {
  const uint32_t u = LoadBEU32(ptr);
  float f = 0.0f;
  std::memcpy(&f, &u, sizeof(f));
  return f;
}

[[gnu::always_inline]] static inline void StoreBEF32(void* ptr, float f) noexcept {
  uint32_t u = 0;
  std::memcpy(&u, &f, sizeof(u));
  StoreBEU32(ptr, u);
}

[[gnu::always_inline]] static inline float32x4_t LoadBEVector(const void* ptr) noexcept {
  const uint8x16_t raw = vld1q_u8(reinterpret_cast<const uint8_t*>(ptr));
  return vreinterpretq_f32_u8(vrev32q_u8(raw));
}

[[gnu::always_inline]] static inline void StoreBEVector(void* ptr, float32x4_t vec) noexcept {
  const uint8x16_t rev = vrev32q_u8(vreinterpretq_u8_f32(vec));
  vst1q_u8(reinterpret_cast<uint8_t*>(ptr), rev);
}

struct DrawDistPresetParams {
  float dist_mult_sq;   // Multiplies eff_dist_sq passed into engine fade/LOD evaluator
  float small_px_lo;    // Hard-cull screen size threshold (obj+16, 1..255) for small props (<6m)
  float small_px_hi;    // Smooth alpha-fade start for small props
  float small_min_d2;   // Never hard-cull small props closer than sqrt(small_min_d2) meters
  float med_px_lo;      // Hard-cull screen size threshold for medium props (6..22m)
  float med_px_hi;      // Smooth alpha-fade start for medium props
  float med_min_d2;     // Never hard-cull medium props closer than sqrt(med_min_d2) meters
};

constexpr DrawDistPresetParams kDrawDistPresets[4] = {
    // 0: Ultra (100% vanilla)
    {1.00f,  0.0f,  0.0f, 1e9f,  0.0f,  0.0f, 1e9f},
    // 1: High (~80% draw dist — subtle, zero noticeable change, trims tiny distant clutter)
    {1.35f,  6.0f, 10.0f, 2304.0f,  3.0f,  6.0f, 7225.0f},  // 48m small, 85m med
    // 2: Med  (~65% draw dist — recommended Konoha balance: buildings/terrain/sky 100%, small/med smoothly fade)
    {1.85f, 11.0f, 18.0f, 1156.0f,  6.0f, 10.0f, 3844.0f},  // 34m small, 62m med
    // 3: Low  (~50% draw dist — maximum Konoha FPS & lowest A19 heat)
    {2.60f, 18.0f, 28.0f,  576.0f, 10.0f, 16.0f, 2025.0f},  // 24m small, 45m med
};

struct DrawDistTelemetry {
  uint64_t win_start_ns = 0;
  uint64_t calls = 0;
  uint64_t orig_cull = 0;
  uint64_t early_cull = 0;
  uint64_t extra_cull = 0;
  uint64_t soft_fade = 0;
  uint64_t kept = 0;
  uint64_t bv_small = 0;
  uint64_t bv_med = 0;
  uint64_t bv_big = 0;
  uint64_t kept_px_sum = 0;
  double kept_d_sum = 0.0;
  uint64_t kept_sm_cnt = 0;
  uint32_t sample_cnt = 0;
};
static thread_local DrawDistTelemetry g_dd_tel{};
static thread_local int g_in_octree_vis = 0;

static inline void MaybeFlushDrawDistTelemetry(DrawDistTelemetry& tel, uint8_t* base, int preset) noexcept {
  if (__builtin_expect((++tel.sample_cnt & 4095u) != 0u, 1)) return;
  const uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  if (tel.win_start_ns == 0) {
    tel.win_start_ns = now_ns;
    return;
  }
  if (now_ns - tel.win_start_ns < 5000000000ULL || tel.calls == 0) return;
  const double dt = double(now_ns - tel.win_start_ns) * 1e-9;
  const double inv_c = 100.0 / double(tel.calls);
  const double avg_px = tel.kept_sm_cnt ? (double(tel.kept_px_sum) / double(tel.kept_sm_cnt)) : 0.0;
  const double avg_d = tel.kept_sm_cnt ? (tel.kept_d_sum / double(tel.kept_sm_cnt)) : 0.0;
  const uint32_t g_periph = LoadBEU32(base + 0x82C0EB30u);
  std::fprintf(stderr,
               "[ios_draw_dist] preset=%d calls=%.0f/s | origCull=%.0f%% earlyCull=%.0f%% extraCull=%.0f%% "
               "softFade=%.0f%% kept=%.0f%% | bvS/M/B=%.0f/%.0f/%.0f%% keptSM(avgPx=%.1f,avgD=%.0fm) gPeriph=%u\n",
               preset, double(tel.calls) / dt,
               double(tel.orig_cull) * inv_c, double(tel.early_cull) * inv_c,
               double(tel.extra_cull) * inv_c, double(tel.soft_fade) * inv_c,
               double(tel.kept) * inv_c,
               double(tel.bv_small) * inv_c, double(tel.bv_med) * inv_c, double(tel.bv_big) * inv_c,
               avg_px, avg_d, g_periph);
  tel.win_start_ns = now_ns;
  tel.calls = tel.orig_cull = tel.early_cull = tel.extra_cull = tel.soft_fade = tel.kept = 0;
  tel.bv_small = tel.bv_med = tel.bv_big = 0;
  tel.kept_px_sum = 0;
  tel.kept_d_sum = 0.0;
  tel.kept_sm_cnt = 0;
}

}  // namespace

REX_EXTERN(__imp__sub_8254EF68);
REX_EXTERN(__imp__sub_825E2838);
REX_EXTERN(__imp__sub_825E24C0);
REX_EXTERN(__imp__sub_825E26B0);
REX_EXTERN(__imp__sub_825E2298);
REX_EXTERN(__imp__sub_825E1EF0);
REX_EXTERN(__imp__sub_8267A970);

// sub_8254EF68: 4x4 big-endian matrix multiply (affine fastpath in ARM64 NEON; projective falls back).
REX_HOOK_RAW(sub_8254EF68) {
  if (__builtin_expect(!NarutoIosMathHooksEnabled(), 0)) {
    __imp__sub_8254EF68(ctx, base);
    return;
  }

  const uint8_t* const p1 = base + ctx.r4.u32;
  const uint8_t* const p2 = base + ctx.r5.u32;
  uint8_t* const pd = base + ctx.r3.u32;

  const uint32_t flags1 = LoadBEU32(p1 + 64);
  const uint32_t flags2 = LoadBEU32(p2 + 64);
  if (__builtin_expect(((flags1 | flags2) & 8u) != 0u, 0)) {
    __imp__sub_8254EF68(ctx, base);
    return;
  }

  float32x4_t b0 = vsetq_lane_f32(0.0f, LoadBEVector(p2 + 0), 3);
  float32x4_t b1 = vsetq_lane_f32(0.0f, LoadBEVector(p2 + 16), 3);
  float32x4_t b2 = vsetq_lane_f32(0.0f, LoadBEVector(p2 + 32), 3);
  float32x4_t b3 = vsetq_lane_f32(1.0f, LoadBEVector(p2 + 48), 3);

  const float32x4_t a0 = LoadBEVector(p1 + 0);
  float32x4_t r0 = vmulq_laneq_f32(b1, a0, 1);
  r0 = vfmaq_laneq_f32(r0, b0, a0, 0);
  r0 = vfmaq_laneq_f32(r0, b2, a0, 2);

  const float32x4_t a1 = LoadBEVector(p1 + 16);
  float32x4_t r1 = vmulq_laneq_f32(b1, a1, 1);
  r1 = vfmaq_laneq_f32(r1, b0, a1, 0);
  r1 = vfmaq_laneq_f32(r1, b2, a1, 2);

  const float32x4_t a2 = LoadBEVector(p1 + 32);
  float32x4_t r2 = vmulq_laneq_f32(b1, a2, 1);
  r2 = vfmaq_laneq_f32(r2, b0, a2, 0);
  r2 = vfmaq_laneq_f32(r2, b2, a2, 2);

  const float32x4_t a3 = LoadBEVector(p1 + 48);
  float32x4_t r3 = vmulq_laneq_f32(b1, a3, 1);
  r3 = vfmaq_laneq_f32(r3, b0, a3, 0);
  r3 = vfmaq_laneq_f32(r3, b2, a3, 2);
  r3 = vaddq_f32(r3, b3);

  uint32_t dst_flags = ((flags1 | flags2) & 4u) ? 4u : 0u;
  const uint32_t tx = vgetq_lane_u32(vreinterpretq_u32_f32(r3), 0);
  const uint32_t ty = vgetq_lane_u32(vreinterpretq_u32_f32(r3), 1);
  const uint32_t tz = vgetq_lane_u32(vreinterpretq_u32_f32(r3), 2);
  if (((tx | ty | tz) & 0x7FFFFFFFu) != 0u) {
    dst_flags |= 2u;
  }

  StoreBEVector(pd + 0, r0);
  StoreBEVector(pd + 16, r1);
  StoreBEVector(pd + 32, r2);
  StoreBEVector(pd + 48, r3);
  StoreBEU32(pd + 64, dst_flags);
}

// sub_825E2838: Octree active element flag update & conditional dispatch to sub_825E24C0.
REX_HOOK_RAW(sub_825E2838) {
  if (__builtin_expect(!NarutoIosMathHooksEnabled(), 0)) {
    __imp__sub_825E2838(ctx, base);
    return;
  }

  const uint8_t* const node_ptr = base + ctx.r3.u32;
  const uint32_t count = LoadBEU32(node_ptr + 8);
  if (count == 0u) return;

  const uint64_t arg1 = ctx.r4.u64;
  const uint64_t arg2 = ctx.r5.u64;
  const uint8_t* const items = base + LoadBEU32(node_ptr + 4);

  ++g_in_octree_vis;
  for (uint32_t i = 0; i < count; ++i) {
    const uint32_t item_va = LoadBEU32(items + i * 4u);
    uint8_t* const flags_ptr = base + item_va + 4u;
    const uint32_t flags = LoadBEU32(flags_ptr) | 4u;
    StoreBEU32(flags_ptr, flags);
    if (flags & 0x40000u) {
      ctx.r3.u64 = arg1;
      ctx.r4.u64 = arg2;
      ctx.r5.u64 = item_va;
      __imp__sub_825E24C0(ctx, base);
    }
  }
  --g_in_octree_vis;
}

// Lightweight TLS scope guards for Konoha octree visibility evaluators (elide_lr_stores-safe!).
REX_HOOK_RAW(sub_825E24C0) {
  ++g_in_octree_vis;
  __imp__sub_825E24C0(ctx, base);
  --g_in_octree_vis;
}

REX_HOOK_RAW(sub_825E26B0) {
  ++g_in_octree_vis;
  __imp__sub_825E26B0(ctx, base);
  --g_in_octree_vis;
}

// sub_825E2298: Octree element traversal forwarding unflagged items to sub_825E1EF0.
REX_HOOK_RAW(sub_825E2298) {
  if (__builtin_expect(!NarutoIosMathHooksEnabled(), 0)) {
    __imp__sub_825E2298(ctx, base);
    return;
  }

  const uint8_t* const node_ptr = base + ctx.r3.u32;
  const uint32_t count = LoadBEU32(node_ptr + 8);
  if (count == 0u) return;

  const double f1_val = ctx.f1.f64;
  const uint8_t* const items = base + LoadBEU32(node_ptr + 4);

  for (uint32_t i = 0; i < count; ++i) {
    const uint32_t item_va = LoadBEU32(items + i * 4u);
    const uint32_t flags = LoadBEU32(base + item_va + 4u);
    if ((flags & 0x10200004u) == 0u) {
      ctx.r3.u64 = item_va;
      ctx.f1.f64 = f1_val;
      __imp__sub_825E1EF0(ctx, base);
    }
  }
}

// sub_8267A970: Per-object distance fade / LOD / visibility culling evaluator.
// Called by sub_825E24C0 (partial frustum) & sub_825E26B0 (full frustum):
//   r3 = SceneObject*, r5 = uint32_t* out_culled (stack slot), f1 = eff_dist_sq (meters^2).
//   Object layout (RE-verified from sub_825E24C0 + sub_82659908):
//     +0: flags0 (0x00400002 = renderable 3D visual with projected screen-size byte; 0x80000 = alt AABB offset +48)
//     +4: flags1 (0x10000000 = always-visible/no-cull; 0x4 = culled bit)
//     +16: uint8_t projected screen size (1..255, already written by sub_82659908 before this call)
//     +24: BoundingVolume* (int32 at +20 == -1/-2 -> sphere radius at +12; else AABB min/max)
//     +36: float LOD weight, +40: float fade opacity (culled by caller when <= 4/255 = 0.0156863f)
REX_HOOK_RAW(sub_8267A970) {
  const int preset = std::clamp(NarutoIosDrawDistPreset(), 0, 3);
  if (__builtin_expect(preset <= 0 || g_in_octree_vis <= 0, 0)) {
    __imp__sub_8267A970(ctx, base);
    return;
  }

  const uint32_t obj_va = ctx.r3.u32;
  const double orig_dist_sq = ctx.f1.f64;
  if (__builtin_expect(obj_va < 0x10000u || obj_va >= 0xE0000000u ||
                       !std::isfinite(orig_dist_sq) || orig_dist_sq <= 324.0, 0)) {
    __imp__sub_8267A970(ctx, base);
    return;
  }

  const uint32_t flags0 = LoadBEU32(base + obj_va + 0u);
  const uint32_t flags1 = LoadBEU32(base + obj_va + 4u);
  // Only touch real renderable 3D meshes (flags0 & 0x00400002); NEVER cull lights, triggers, sky, or terrain!
  if (__builtin_expect((flags1 & 0x10000000u) != 0u || (flags0 & 0x00400002u) == 0u, 0)) {
    __imp__sub_8267A970(ctx, base);
    return;
  }

  // Compute squared 3D bounding diagonal (meters^2) directly without sqrt() on hot path
  float diag_sq = 10000.0f;
  const uint32_t bv_va = LoadBEU32(base + obj_va + 24u);
  if (__builtin_expect(bv_va >= 0x10000u && bv_va < 0xE0000000u && (bv_va & 3u) == 0u, 1)) {
    const int32_t bv_type = static_cast<int32_t>(LoadBEU32(base + bv_va + 20u));
    if (bv_type == -1 || bv_type == -2) {
      const float rad = LoadBEF32(base + bv_va + 12u);
      if (std::isfinite(rad) && rad > 0.0f && rad < 10000.0f) {
        diag_sq = rad * rad * 4.0f;
      }
    } else {
      const uint32_t off = (flags0 & 0x80000u) ? 48u : 0u;
      const float dx = LoadBEF32(base + bv_va + off + 12u) - LoadBEF32(base + bv_va + off + 0u);
      const float dy = LoadBEF32(base + bv_va + off + 16u) - LoadBEF32(base + bv_va + off + 4u);
      const float dz = LoadBEF32(base + bv_va + off + 20u) - LoadBEF32(base + bv_va + off + 8u);
      const float d2 = dx * dx + dy * dy + dz * dz;
      if (std::isfinite(d2) && d2 > 0.0f && d2 < 1e8f) {
        diag_sq = d2;
      }
    }
  }

  auto& tel = g_dd_tel;
  ++tel.calls;
  if (diag_sq >= 784.0f) {  // >= 28m: large buildings, mountains, terrain -> 100% vanilla untouched
    ++tel.bv_big;
    __imp__sub_8267A970(ctx, base);
    ++tel.kept;
    MaybeFlushDrawDistTelemetry(tel, base, preset);
    return;
  }

  const bool is_small = (diag_sq < 36.0f);   // < 6m
  const bool is_med = (!is_small && diag_sq < 484.0f);  // 6m .. 22m
  if (is_small) ++tel.bv_small;
  else if (is_med) ++tel.bv_med;
  else ++tel.bv_big;

  const auto& P = kDrawDistPresets[preset];
  const uint32_t out_cull_va = ctx.r5.u32;
  const uint32_t sp_va = ctx.r1.u32;
  const bool valid_out_cull = (out_cull_va >= sp_va && out_cull_va <= sp_va + 512u && (out_cull_va & 3u) == 0u);
  const uint8_t screen_px = base[obj_va + 16u];

  // Fast Early-Out BEFORE invoking guest sub_8267A970: saves both GPU draw calls AND guest CPU!
  if ((is_small || is_med) && valid_out_cull) {
    const float px_lo = is_small ? P.small_px_lo : P.med_px_lo;
    const double min_d2 = is_small ? double(P.small_min_d2) : double(P.med_min_d2);
    if (orig_dist_sq > min_d2 && float(screen_px) <= px_lo) {
      StoreBEU32(base + out_cull_va, 1u);
      StoreBEF32(base + obj_va + 40u, 0.0f);
      StoreBEF32(base + obj_va + 36u, 0.0f);
      ctx.r3.u64 = 0;
      ++tel.early_cull;
      MaybeFlushDrawDistTelemetry(tel, base, preset);
      return;
    }
  }

  // Stage 1: Smoothly scale eff_dist_sq for small & medium meshes beyond 18m (sqrt only in 14m..28m band)
  if (P.dist_mult_sq > 1.01f) {
    const float dist_ramp = std::clamp(float((orig_dist_sq - 324.0) * (1.0 / 900.0)), 0.0f, 1.0f);  // 18m -> 35m
    const float size_ramp = (diag_sq <= 196.0f)
        ? 1.0f
        : std::clamp((28.0f - std::sqrt(diag_sq)) * (1.0f / 14.0f), 0.0f, 1.0f);
    const float eff_mult = 1.0f + (P.dist_mult_sq - 1.0f) * dist_ramp * size_ramp;
    ctx.f1.f64 = orig_dist_sq * double(eff_mult);
  }

  // Call the original engine distance/LOD/fade evaluator
  __imp__sub_8267A970(ctx, base);

  // Stage 2: Smooth screen-size alpha fade for distant small & medium 3D meshes (zero popping!)
  const bool already_culled = valid_out_cull && (LoadBEU32(base + out_cull_va) != 0u);
  const float cur_fade = LoadBEF32(base + obj_va + 40u);

  if (already_culled || !std::isfinite(cur_fade) || cur_fade <= 0.0156863f) {
    ++tel.orig_cull;
  } else if (is_small || is_med) {
    const float px_lo = is_small ? P.small_px_lo : P.med_px_lo;
    const float px_hi = is_small ? P.small_px_hi : P.med_px_hi;
    const double min_d2 = is_small ? double(P.small_min_d2) : double(P.med_min_d2);

    if (orig_dist_sq > min_d2 && float(screen_px) < px_hi) {
      const float t = (float(screen_px) - px_lo) / std::max(1.0f, px_hi - px_lo);
      const float nf = cur_fade * std::clamp(t, 0.0f, 1.0f);
      StoreBEF32(base + obj_va + 40u, nf);
      if (nf <= 0.0156863f) {
        if (valid_out_cull) StoreBEU32(base + out_cull_va, 1u);
        ++tel.extra_cull;
      } else {
        ++tel.soft_fade;
      }
    } else {
      ++tel.kept;
      if ((tel.sample_cnt & 15u) == 0u) {
        tel.kept_px_sum += screen_px;
        tel.kept_d_sum += std::sqrt(orig_dist_sq);
        ++tel.kept_sm_cnt;
      }
    }
  } else {
    ++tel.kept;
  }

  MaybeFlushDrawDistTelemetry(tel, base, preset);
}

#endif  // __APPLE__ && TARGET_OS_IPHONE
"""


IOS_HEAP_BITMAP_METHODS_CPP = r"""
static inline bool NarutoIosHeapBitmapEnabled() noexcept {
  static int s_en = -1;
  if (__builtin_expect(s_en < 0, 0)) {
    const char* v = std::getenv("NARUTO_IOS_HEAP_BITMAP");
    s_en = (v && v[0] == '0') ? 0 : 1;
  }
  return s_en != 0;
}

void BaseHeap::SetFreeBits(uint32_t start_page, uint32_t count, bool free) {
  if (free_bits_.empty() || !count) return;
  uint32_t end_page = start_page + count - 1;
  uint32_t start_word = start_page / 64;
  uint32_t end_word = end_page / 64;
  uint32_t start_bit = start_page % 64;
  uint32_t end_bit = end_page % 64;
  if (start_word == end_word) {
    uint64_t mask = (count >= 64) ? ~0ULL : (((1ULL << count) - 1) << start_bit);
    if (free) free_bits_[start_word] |= mask;
    else free_bits_[start_word] &= ~mask;
    return;
  }
  uint64_t first_mask = (~0ULL) << start_bit;
  if (free) free_bits_[start_word] |= first_mask;
  else free_bits_[start_word] &= ~first_mask;
  for (uint32_t w = start_word + 1; w < end_word; ++w) {
    free_bits_[w] = free ? (~0ULL) : 0ULL;
  }
  uint64_t last_mask = (end_bit == 63) ? (~0ULL) : ((1ULL << (end_bit + 1)) - 1);
  if (free) free_bits_[end_word] |= last_mask;
  else free_bits_[end_word] &= ~last_mask;
}

bool BaseHeap::IsRangeFreeBitmap(uint32_t start_page, uint32_t count) const {
  if (free_bits_.empty() || !count) return false;
  uint32_t end_page = start_page + count - 1;
  uint32_t start_word = start_page / 64;
  uint32_t end_word = end_page / 64;
  uint32_t start_bit = start_page % 64;
  uint32_t end_bit = end_page % 64;
  if (start_word == end_word) {
    uint64_t mask = (count >= 64) ? ~0ULL : (((1ULL << count) - 1) << start_bit);
    return (free_bits_[start_word] & mask) == mask;
  }
  uint64_t first_mask = (~0ULL) << start_bit;
  if ((free_bits_[start_word] & first_mask) != first_mask) return false;
  for (uint32_t w = start_word + 1; w < end_word; ++w) {
    if (free_bits_[w] != ~0ULL) return false;
  }
  uint64_t last_mask = (end_bit == 63) ? (~0ULL) : ((1ULL << (end_bit + 1)) - 1);
  return (free_bits_[end_word] & last_mask) == last_mask;
}

uint32_t BaseHeap::FindFreeRangeBitmap(uint32_t low_page_number, uint32_t high_page_number,
                                       uint32_t page_count, uint32_t page_scan_stride,
                                       bool top_down) const {
  if (page_count > high_page_number + 1 - low_page_number) return UINT_MAX;
  uint32_t max_base_page_number = high_page_number + 1 - page_count;
  if (top_down) {
    max_base_page_number -= max_base_page_number % page_scan_stride;
    for (int64_t base_page_number = max_base_page_number; base_page_number >= (int64_t)low_page_number;
         base_page_number -= page_scan_stride) {
      uint32_t word_idx = uint32_t(base_page_number) / 64;
      uint64_t w = free_bits_[word_idx];
      if (w == 0ULL) {
        int64_t skip_to = int64_t(word_idx) * 64 - 1;
        if (skip_to < (int64_t)low_page_number) break;
        skip_to -= skip_to % page_scan_stride;
        base_page_number = skip_to + page_scan_stride;
        continue;
      }
      uint32_t bit_idx = uint32_t(base_page_number) % 64;
      if ((w & (1ULL << bit_idx)) == 0ULL) continue;
      if (IsRangeFreeBitmap(uint32_t(base_page_number), page_count)) return uint32_t(base_page_number);
      uint64_t remaining_in_word = (w >> bit_idx);
      uint32_t bits_to_check = std::min(page_count, 64u - bit_idx);
      uint64_t expected_mask = (bits_to_check >= 64) ? ~0ULL : ((1ULL << bits_to_check) - 1);
      if ((remaining_in_word & expected_mask) != expected_mask) {
        uint64_t zero_bits = ~remaining_in_word & expected_mask;
        uint32_t first_zero = __builtin_ctzll(zero_bits);
        uint32_t taken_page = uint32_t(base_page_number) + first_zero;
        if (page_count > taken_page) break;
        int64_t skip_to = int64_t(taken_page) - page_count;
        skip_to -= skip_to % page_scan_stride;
        base_page_number = skip_to + page_scan_stride;
      }
    }
  } else {
    const uint32_t phase = low_page_number % page_scan_stride;
    auto align_up_phase = [page_scan_stride, phase](int64_t p) -> int64_t {
      int64_t rem = p % page_scan_stride;
      int64_t diff = int64_t(phase) - rem;
      if (diff < 0) diff += page_scan_stride;
      return p + diff;
    };
    for (int64_t base_page_number = low_page_number; base_page_number <= int64_t(max_base_page_number);
         base_page_number += page_scan_stride) {
      uint32_t word_idx = uint32_t(base_page_number) / 64;
      uint64_t w = free_bits_[word_idx];
      if (w == 0ULL) {
        int64_t next = align_up_phase(int64_t(word_idx + 1) * 64);
        base_page_number = next - page_scan_stride;
        continue;
      }
      uint32_t bit_idx = uint32_t(base_page_number) % 64;
      if ((w & (1ULL << bit_idx)) == 0ULL) continue;
      if (IsRangeFreeBitmap(uint32_t(base_page_number), page_count)) return uint32_t(base_page_number);
      uint64_t remaining_in_word = (w >> bit_idx);
      uint32_t bits_to_check = std::min(page_count, 64u - bit_idx);
      uint64_t expected_mask = (bits_to_check >= 64) ? ~0ULL : ((1ULL << bits_to_check) - 1);
      if ((remaining_in_word & expected_mask) != expected_mask) {
        uint64_t zero_bits = ~remaining_in_word & expected_mask;
        uint32_t first_zero = __builtin_ctzll(zero_bits);
        int64_t taken_page = base_page_number + first_zero;
        int64_t next = align_up_phase(taken_page + 1);
        base_page_number = next - page_scan_stride;
      }
    }
  }
  return UINT_MAX;
}
"""


IOS_PHYS_POOL_CPP = r"""
namespace {
struct NarutoPhysicalPoolBlock {
  uint32_t addr = 0;
  uint32_t size = 0;
  uint32_t protect_bits = 0;
  uint32_t alignment = 0;
};

class NarutoPhysicalMemoryPool {
 public:
  static inline bool Enabled() noexcept {
    static int s_en = -1;
    if (__builtin_expect(s_en < 0, 0)) {
      const char* v = std::getenv("NARUTO_IOS_PHYS_POOL");
      s_en = (v && v[0] == '0') ? 0 : 1;
    }
    return s_en != 0;
  }

  static inline size_t MaxBytes() noexcept {
    static size_t s_max = 0;
    if (__builtin_expect(s_max == 0, 0)) {
      long mb = 16;
      if (const char* v = std::getenv("NARUTO_IOS_PHYS_POOL_MB"); v && v[0]) {
        mb = std::clamp<long>(std::strtol(v, nullptr, 10), 1L, 64L);
      }
      s_max = static_cast<size_t>(mb) * 1024u * 1024u;
    }
    return s_max;
  }

  bool TryAlloc(uint32_t size, uint32_t protect_bits, uint32_t alignment, uint32_t* out_addr) {
    if (!Enabled()) return false;
    std::lock_guard lock(mutex_);
    for (size_t i = 0; i < free_blocks_.size(); ++i) {
      const auto& b = free_blocks_[i];
      if (b.size == size && b.protect_bits == protect_bits &&
          (alignment == 0u || (b.addr % alignment) == 0u)) {
        *out_addr = b.addr;
        allocated_blocks_[b.addr] = b;
        total_pooled_bytes_ -= b.size;
        free_blocks_.erase(free_blocks_.begin() + i);
        return true;
      }
    }
    return false;
  }

  void RecordAlloc(uint32_t addr, uint32_t size, uint32_t protect_bits, uint32_t alignment) {
    if (!Enabled()) return;
    std::lock_guard lock(mutex_);
    allocated_blocks_[addr] = {addr, size, protect_bits, alignment};
  }

  bool TryFree(uint32_t addr) {
    if (!Enabled()) return false;
    std::lock_guard lock(mutex_);
    auto it = allocated_blocks_.find(addr);
    if (it == allocated_blocks_.end()) return false;
    NarutoPhysicalPoolBlock b = it->second;
    allocated_blocks_.erase(it);
    if (total_pooled_bytes_ + b.size <= MaxBytes()) {
      free_blocks_.push_back(b);
      total_pooled_bytes_ += b.size;
      return true;
    }
    return false;
  }

  bool DrainAll(std::vector<uint32_t>& out_addrs) {
    std::lock_guard lock(mutex_);
    if (free_blocks_.empty()) return false;
    out_addrs.reserve(free_blocks_.size());
    for (const auto& b : free_blocks_) out_addrs.push_back(b.addr);
    free_blocks_.clear();
    total_pooled_bytes_ = 0;
    return true;
  }

 private:
  std::mutex mutex_;
  std::vector<NarutoPhysicalPoolBlock> free_blocks_;
  std::unordered_map<uint32_t, NarutoPhysicalPoolBlock> allocated_blocks_;
  size_t total_pooled_bytes_ = 0;
};

static NarutoPhysicalMemoryPool g_naruto_physical_pool;
}  // namespace
"""

def patch_sdk_perm_fz_dn(sdk: Path):
    """Permanently enables ARM64 FZ/FZ16 + DN in FPSCR on iOS so pipeline-flushing msr fpcr instructions
    never fire during gameplay (compile-time opt-out: -DNARUTO_IOS_PERM_FZ_OFF=1)."""
    fpscr_h = sdk / 'include/rex/platform/fpscr.h'
    ctx_h = sdk / 'include/rex/ppc/context.h'
    if not fpscr_h.is_file() or not ctx_h.is_file():
        print('[PATCH][FZ][SKIP] fpscr.h or ppc/context.h missing', flush=True)
        return

    marker = make_marker('SDK_PERM_FZ_DN_V1')
    f_raw = fpscr_h.read_text(encoding='utf-8', errors='replace')
    c_raw = ctx_h.read_text(encoding='utf-8', errors='replace')
    if marker in f_raw and marker in c_raw:
        return

    arm_idx = f_raw.find('defined(__aarch64__)')
    if arm_idx < 0:
        print('[PATCH][FZ][SKIP] ARM64 block not found in fpscr.h', flush=True)
        return
    init_re = re.compile(
        r'(static\s+inline\s+void\s+InitHostExceptions\s*\(\s*u32&\s+csr\s*\)\s*(?:noexcept\s*)?\{[\s\S]*?csr\s*&=\s*~ExceptionMask\s*;)'
    )
    m_init = init_re.search(f_raw, arm_idx)
    if not m_init:
        print('[PATCH][FZ][SKIP] InitHostExceptions anchor not matched in fpscr.h', flush=True)
        return
    f_new = (
        f_raw[:m_init.end()]
        + '\n#if defined(__APPLE__) && TARGET_OS_IPHONE && !defined(NARUTO_IOS_PERM_FZ_OFF)\n'
          '    csr |= FlushMask | (1u << 25);  // Permanent FZ/FZ16 + DN on Apple Silicon\n'
          '#endif'
        + f_raw[m_init.end():]
    )
    if 'TargetConditionals.h' not in f_new:
        f_new = '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n' + f_new

    dis_re = re.compile(r'(inline\s+void\s+disableFlushMode(?:Unconditional)?\s*\(\s*\)\s*(?:noexcept\s*)?\{)')
    hits = list(dis_re.finditer(c_raw))
    if not hits:
        print('[PATCH][FZ][SKIP] disableFlushMode anchor not matched in ppc/context.h', flush=True)
        return
    c_new = dis_re.sub(
        r'\1\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE && defined(__aarch64__) && !defined(NARUTO_IOS_PERM_FZ_OFF)\n'
        '    return;\n'
        '#endif',
        c_raw,
    )
    en_re = re.compile(r'(inline\s+void\s+enableFlushMode(?:Unconditional)?\s*\(\s*\)\s*(?:noexcept\s*)?\{)')
    en_hits = list(en_re.finditer(c_new))
    c_new = en_re.sub(
        r'\1\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE && defined(__aarch64__) && !defined(NARUTO_IOS_PERM_FZ_OFF)\n'
        '    return;\n'
        '#endif',
        c_new,
    )
    if 'TargetConditionals.h' not in c_new:
        c_new = '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n' + c_new

    fpscr_h.write_text(f'{marker}\n{f_new}', encoding='utf-8')
    ctx_h.write_text(f'{marker}\n{c_new}', encoding='utf-8')
    print(f'[PATCH][OK] Permanent ARM64 FZ/DN applied to fpscr.h + ppc/context.h (disable={len(hits)}, enable={len(en_hits)}, zero msr fpcr)', flush=True)


def patch_sdk_heap_bitmap(sdk: Path):
    """Atomic 64-bit L1-resident free-page bitmap (BaseHeap::free_bits_) for xmemory.h + xmemory.cpp.
    Replaces linear 131,072-page scans in BaseHeap::AllocRange with __builtin_ctzll word scans.
    Runtime opt-out: NARUTO_IOS_HEAP_BITMAP=0 in ios_env.txt."""
    xh = sdk / 'include/rex/system/xmemory.h'
    xc = sdk / 'src/system/xmemory.cpp'
    if not xh.is_file() or not xc.is_file():
        print('[PATCH][HEAP_BMP][SKIP] xmemory.h or xmemory.cpp missing', flush=True)
        return
    marker = make_marker('SDK_HEAP_BITMAP_V1')
    h_raw = xh.read_text(encoding='utf-8', errors='replace')
    c_raw = xc.read_text(encoding='utf-8', errors='replace')
    if marker in h_raw and marker in c_raw:
        return
    if 'free_bits_' in h_raw or 'free_bits_' in c_raw:
        print('[PATCH][HEAP_BMP][SKIP] free_bits_ already present in SDK', flush=True)
        return

    h_anchor = '  std::vector<PageEntry> page_table_;'
    if h_raw.count(h_anchor) != 1:
        print('[PATCH][HEAP_BMP][SKIP] page_table_ anchor miss in xmemory.h', flush=True)
        return
    h_new = h_raw.replace(
        h_anchor,
        '  void SetFreeBits(uint32_t start_page, uint32_t page_count, bool free);\n'
        '  bool IsRangeFreeBitmap(uint32_t start_page, uint32_t page_count) const;\n'
        '  uint32_t FindFreeRangeBitmap(uint32_t low_page, uint32_t high_page, uint32_t page_count,\n'
        '                               uint32_t page_scan_stride, bool top_down) const;\n'
        '  std::vector<PageEntry> page_table_;\n'
        '  std::vector<uint64_t> free_bits_;',
        1,
    )

    c_new = c_raw
    if '<cstdlib>' not in c_new:
        c_new = '#include <cstdlib>\n' + c_new
    if '<climits>' not in c_new:
        c_new = '#include <climits>\n' + c_new

    init_old = (
        '  page_table_.resize(heap_size / page_size);\n'
        '  unreserved_page_count_ = uint32_t(page_table_.size());\n'
        '}'
    )
    init_new = (
        '  page_table_.resize(heap_size / page_size);\n'
        '  unreserved_page_count_ = uint32_t(page_table_.size());\n'
        '  free_bits_.assign((page_table_.size() + 63) / 64, ~0ULL);\n'
        '  uint32_t excess = uint32_t(((page_table_.size() + 63) / 64) * 64 - page_table_.size());\n'
        '  if (excess > 0 && !free_bits_.empty()) {\n'
        '    free_bits_.back() &= (~0ULL >> excess);\n'
        '  }\n'
        '}'
    )
    if c_new.count(init_old) != 1:
        print('[PATCH][HEAP_BMP][SKIP] Initialize anchor miss in xmemory.cpp', flush=True)
        return
    c_new = c_new.replace(init_old, init_new, 1)

    dispose_re = re.compile(r'(void\s+BaseHeap::Dispose\s*\(\s*\)\s*\{[\s\S]*?\n\})')
    m_disp = dispose_re.search(c_new)
    if not m_disp:
        print('[PATCH][HEAP_BMP][SKIP] Dispose anchor miss in xmemory.cpp', flush=True)
        return
    disp_body = m_disp.group(1)
    disp_patched = disp_body[:-1] + '  free_bits_.clear();\n}' + IOS_HEAP_BITMAP_METHODS_CPP
    c_new = c_new[:m_disp.start()] + disp_patched + c_new[m_disp.end():]

    reset_old = '  std::memset(page_table_.data(), 0, sizeof(PageEntry) * page_table_.size());'
    reset_new = (
        '  std::memset(page_table_.data(), 0, sizeof(PageEntry) * page_table_.size());\n'
        '  free_bits_.assign((page_table_.size() + 63) / 64, ~0ULL);\n'
        '  uint32_t excess = uint32_t(((page_table_.size() + 63) / 64) * 64 - page_table_.size());\n'
        '  if (excess > 0 && !free_bits_.empty()) {\n'
        '    free_bits_.back() &= (~0ULL >> excess);\n'
        '  }'
    )
    if c_new.count(reset_old) != 1:
        print('[PATCH][HEAP_BMP][SKIP] Reset anchor miss in xmemory.cpp', flush=True)
        return
    c_new = c_new.replace(reset_old, reset_new, 1)

    restore_re = re.compile(r'(bool\s+BaseHeap::Restore\s*\([^)]*\)\s*\{[\s\S]*?)(\n  return true;\n\})')
    m_rest = restore_re.search(c_new)
    if m_rest:
        rest_rebuild = (
            '\n  free_bits_.assign((page_table_.size() + 63) / 64, 0ULL);\n'
            '  for (size_t i = 0; i < page_table_.size(); ++i) {\n'
            '    if (!page_table_[i].state) free_bits_[i / 64] |= (1ULL << (i % 64));\n'
            '  }'
        )
        c_new = c_new[:m_rest.start(2)] + rest_rebuild + c_new[m_rest.start(2):]

    state_set_pat = re.compile(
        r'(    page_entry\.state = memory::kMemoryAllocationReserve \| allocation_type;\n  \}\n)'
    )
    n_sets = len(state_set_pat.findall(c_new))
    if n_sets < 2:
        print(f'[PATCH][HEAP_BMP][SKIP] Expected >=2 Alloc page_entry.state loops, found {n_sets}', flush=True)
        return
    c_new = state_set_pat.sub(r'\1  SetFreeBits(start_page_number, page_count, false);\n', c_new)

    rel_old = (
        '    page_entry.qword = 0;\n'
        '    unreserved_page_count_++;\n'
        '  }\n'
    )
    if c_new.count(rel_old) != 1:
        print('[PATCH][HEAP_BMP][SKIP] Release anchor miss in xmemory.cpp', flush=True)
        return
    c_new = c_new.replace(
        rel_old,
        rel_old + '  SetFreeBits(base_page_number, base_page_entry.region_page_count, true);\n',
        1,
    )

    ar_start = (
        '  uint32_t page_scan_stride = alignment >> page_size_shift_;\n'
        '  uint32_t max_base_page_number = high_page_number + 1 - page_count;\n'
        '  if (top_down) {'
    )
    ar_end = '  if (start_page_number == UINT_MAX || end_page_number == UINT_MAX) {'
    if c_new.count(ar_start) != 1 or c_new.count(ar_end) != 1:
        print('[PATCH][HEAP_BMP][SKIP] AllocRange scan anchors not matched in xmemory.cpp', flush=True)
        return
    p0 = c_new.index(ar_start)
    p1 = c_new.index(ar_end, p0)
    ar_head = (
        '  uint32_t page_scan_stride = alignment >> page_size_shift_;\n'
        '  uint32_t max_base_page_number = high_page_number + 1 - page_count;\n'
        '  if (NarutoIosHeapBitmapEnabled() && !free_bits_.empty()) {\n'
        '    start_page_number = FindFreeRangeBitmap(low_page_number, high_page_number, page_count,\n'
        '                                            page_scan_stride, top_down);\n'
        '    if (start_page_number != UINT_MAX) end_page_number = start_page_number + page_count - 1;\n'
        '  } else {\n'
        '  if (top_down) {'
    )
    mid_scan = c_new[p0 + len(ar_start):p1]
    c_new = c_new[:p0] + ar_head + mid_scan + '  }\n' + c_new[p1:]

    xh.write_text(f'{marker}\n{h_new}', encoding='utf-8')
    xc.write_text(f'{marker}\n{c_new}', encoding='utf-8')
    print(f'[PATCH][OK] 64-bit BaseHeap::free_bits_ bitmap applied to xmemory.h + xmemory.cpp (alloc_sites={n_sets})', flush=True)


def patch_sdk_physical_pool(sdk: Path):
    """Adds a 16 MB lock-protected reuse pool in xboxkrnl_memory.cpp for frequent 4KB physical allocs
    (MmAllocatePhysicalMemoryEx / MmFreePhysicalMemory). Uses resilient function-scoped regex matching
    so it survives upstream trace/release-order patches. Runtime opt-out: NARUTO_IOS_PHYS_POOL=0."""
    target = sdk / 'src/kernel/xboxkrnl/xboxkrnl_memory.cpp'
    if not target.is_file():
        print('[PATCH][PHYS_POOL][SKIP] xboxkrnl_memory.cpp missing', flush=True)
        return
    marker = make_marker('SDK_PHYS_POOL_V2')
    raw = target.read_text(encoding='utf-8', errors='replace')
    if marker in raw or 'NarutoPhysicalMemoryPool' in raw:
        return

    ns_anchor = 'namespace rex::kernel::xboxkrnl {'
    if raw.count(ns_anchor) != 1:
        print('[PATCH][PHYS_POOL][SKIP] namespace anchor not found in xboxkrnl_memory.cpp', flush=True)
        return

    def _find_balanced_fn_end(src: str, open_brace_idx: int) -> int:
        depth = 0
        i = open_brace_idx
        n = len(src)
        while i < n:
            ch = src[i]
            if ch == '/' and i + 1 < n and src[i + 1] == '/':
                j = src.find('\n', i)
                i = n if j < 0 else j + 1
                continue
            if ch == '/' and i + 1 < n and src[i + 1] == '*':
                j = src.find('*/', i + 2)
                i = n if j < 0 else j + 2
                continue
            if ch in ('"', "'"):
                q = ch
                i += 1
                while i < n:
                    if src[i] == '\\':
                        i += 2
                    elif src[i] == q:
                        i += 1
                        break
                    else:
                        i += 1
                continue
            if ch == '{':
                depth += 1
            elif ch == '}':
                depth -= 1
                if depth == 0:
                    return i + 1
            i += 1
        return -1

    m_alloc_fn = re.search(r'\bMmAllocatePhysicalMemoryEx(?:_entry)?\s*\([^)]*\)\s*\{', raw)
    m_free_fn = re.search(r'\bvoid\s+MmFreePhysicalMemory(?:_entry)?\s*\([^)]*\)\s*\{', raw)
    if not m_alloc_fn or not m_free_fn:
        print(f'[PATCH][PHYS_POOL][SKIP] Function anchors missing (alloc={bool(m_alloc_fn)}, free={bool(m_free_fn)})', flush=True)
        return

    # Extract EXACT balanced { ... } bodies so regexes can NEVER leak into adjacent functions!
    alloc_start = m_alloc_fn.start()
    alloc_end = _find_balanced_fn_end(raw, m_alloc_fn.end() - 1)
    free_start = m_free_fn.start()
    free_end = _find_balanced_fn_end(raw, m_free_fn.end() - 1)
    if alloc_end <= alloc_start or free_end <= free_start:
        print('[PATCH][PHYS_POOL][SKIP] Unbalanced function braces in xboxkrnl_memory.cpp', flush=True)
        return
    alloc_slice = raw[alloc_start:alloc_end]
    free_slice = raw[free_start:free_end]

    # Verify 1-arg BaseHeap::Release(base_address) exists inside MmFreePhysicalMemory before emitting dh->Release(da)
    if not re.search(r'\bheap->Release\s*\(\s*base_address\s*\)', free_slice):
        print('[PATCH][PHYS_POOL][SKIP] 1-arg heap->Release(base_address) not found in MmFreePhysicalMemory', flush=True)
        return

    # 1. Find adjusted_alignment line in MmAllocatePhysicalMemoryEx
    adj_re = re.compile(r'([ \t]*uint32_t\s+adjusted_alignment\s*=\s*[^;\n]+;)')
    m_adj = adj_re.search(alloc_slice)

    # 2. Find heap->AllocRange(...) failure block in MmAllocatePhysicalMemoryEx
    alloc_range_re = re.compile(
        r'([ \t]*if\s*\(\s*!heap->AllocRange\s*\(([^;{}]+?)\)\s*\)\s*\{[\s\S]*?return\s+0\s*;\s*\})'
    )
    m_ar = alloc_range_re.search(alloc_slice)

    # 3. Find LookupHeap(base_address) strictly inside MmFreePhysicalMemory
    free_lookup_re = re.compile(r'([ \t]*auto\s*\*?\s*heap\s*=\s*REX_KERNEL_MEMORY\(\)->LookupHeap\s*\(\s*base_address\s*\)\s*;)')
    m_fl = free_lookup_re.search(free_slice)

    if not m_adj or not m_ar or not m_fl:
        print(
            f'[PATCH][PHYS_POOL][SKIP] Regex anchor miss in xboxkrnl_memory.cpp '
            f'(adj={bool(m_adj)}, alloc_range={bool(m_ar)}, free_lookup={bool(m_fl)})',
            flush=True,
        )
        return

    ar_args = m_ar.group(2)
    pre_adj = alloc_slice[:m_adj.start()]
    if 'page_size' not in pre_adj or 'adjusted_size' not in pre_adj or 'base_address' not in ar_args:
        print('[PATCH][PHYS_POOL][SKIP] Variable scope guard triggered in xboxkrnl_memory.cpp', flush=True)
        return
    # Pick protect variable strictly from scope BEFORE m_adj so compilation can never fail
    prot_var = 'protect_bits' if 'protect_bits' in pre_adj else ('protect' if 'protect' in pre_adj else None)
    if not prot_var:
        print('[PATCH][PHYS_POOL][SKIP] Protect parameter not in scope before adjusted_alignment', flush=True)
        return
    has_min_max = ('min_addr_range' in pre_adj and 'max_addr_range' in pre_adj)
    range_cond = 'min_addr_range == 0 && max_addr_range == 0xFFFFFFFFu && ' if has_min_max else ''
    flags_cond = 'flags == 0 && ' if 'flags' in m_alloc_fn.group(0) else ''

    adj_inject = (
        f'{m_adj.group(1)}\n'
        f'  const bool naruto_can_pool = ({flags_cond}{range_cond}\n'
        '                                page_size == 4096 && NarutoPhysicalMemoryPool::Enabled());\n'
        '  if (naruto_can_pool) {\n'
        '    uint32_t pooled_addr = 0;\n'
        '    const uint32_t eff_align = std::max<uint32_t>(page_size, adjusted_alignment);\n'
        f'    if (g_naruto_physical_pool.TryAlloc(adjusted_size, uint32_t({prot_var}), eff_align, &pooled_addr)) {{\n'
        '      if (void* host_ptr = REX_KERNEL_MEMORY()->TranslateVirtual(pooled_addr)) {\n'
        '        std::memset(host_ptr, 0, adjusted_size);\n'
        '      }\n'
        '      return pooled_addr;\n'
        '    }\n'
        '  }'
    )

    ar_inject = (
        f'  if (!heap->AllocRange({ar_args})) {{\n'
        '    std::vector<uint32_t> drained;\n'
        '    if (g_naruto_physical_pool.DrainAll(drained)) {\n'
        '      for (uint32_t da : drained) {\n'
        '        if (auto dh = REX_KERNEL_MEMORY()->LookupHeap(da)) dh->Release(da);\n'
        '      }\n'
        f'      if (!heap->AllocRange({ar_args})) {{\n'
        '        return 0;\n'
        '      }\n'
        '    } else {\n'
        '      return 0;\n'
        '    }\n'
        '  }\n'
        '  if (naruto_can_pool) {\n'
        f'    g_naruto_physical_pool.RecordAlloc(base_address, adjusted_size, uint32_t({prot_var}),\n'
        '                                       std::max<uint32_t>(page_size, adjusted_alignment));\n'
        '  }'
    )

    free_inject = (
        '  if (g_naruto_physical_pool.TryFree(base_address)) {\n'
        '    return;\n'
        '  }\n'
        f'{m_fl.group(1)}'
    )

    # Apply edits from highest offset to lowest so indices stay exact
    edits = [
        (alloc_start + m_adj.start(), alloc_start + m_adj.end(), adj_inject),
        (alloc_start + m_ar.start(), alloc_start + m_ar.end(), ar_inject),
        (free_start + m_fl.start(), free_start + m_fl.end(), free_inject),
    ]
    edits.sort(key=lambda x: x[0], reverse=True)
    updated = raw
    for s_i, e_i, repl in edits:
        updated = updated[:s_i] + repl + updated[e_i:]

    updated = updated.replace(ns_anchor, ns_anchor + '\n' + IOS_PHYS_POOL_CPP, 1)
    extra_hdrs = ''
    for inc in ('<algorithm>', '<cstdlib>', '<cstring>', '<mutex>', '<unordered_map>', '<vector>'):
        if inc not in updated:
            extra_hdrs += f'#include {inc}\n'

    target.write_text(f'{marker}\n{extra_hdrs}{updated}', encoding='utf-8')
    print(f'[PATCH][OK] 16MB NarutoPhysicalMemoryPool applied to xboxkrnl_memory.cpp (prot={prot_var})', flush=True)

def patch_sdk_indirect_cache(sdk: Path):
    """Adds a 16-entry thread-local direct-mapped cache in ResolveIndirectFunction (function_dispatcher.cpp)."""
    target = sdk / 'src/system/function_dispatcher.cpp'
    if not target.is_file():
        return

    def transform(text: str) -> str:
        if 'tl_cache[slot]' in text:
            return text
        fn_re = re.compile(
            r'(PPCFunc\*\s+ResolveIndirectFunction\s*\(\s*uint32_t\s+(\w+)\s*\)\s*\{)'
            r'([\s\S]*?)'
            r'(if\s*\(\s*PPCFunc\*\s+(\w+)\s*=\s*(\w+)->GetFunction\s*\(\s*\2\s*\)\s*\)\s*(?:\[\[likely\]\]\s*)?\{[\s\S]*?return\s+\5\s*;[\s\S]*?\})',
            re.MULTILINE,
        )
        m = fn_re.search(text)
        if not m:
            return text
        hdr, arg, mid, get_block, fvar, dvar = m.groups()
        cache_decl = (
            '\n  struct NarutoIndirectCacheEntry {\n'
            '    uint32_t target;\n'
            '    PPCFunc* func;\n'
            '  };\n'
            '  thread_local NarutoIndirectCacheEntry tl_cache[16]{};\n'
            f'  const uint32_t slot = ({arg} >> 2) & 15u;\n'
            f'  if (tl_cache[slot].target == {arg} && tl_cache[slot].func) [[likely]] {{\n'
            '    return tl_cache[slot].func;\n'
            '  }\n'
        )
        new_get = (
            f'if (PPCFunc* {fvar} = {dvar}->GetFunction({arg})) [[likely]] {{\n'
            f'    tl_cache[slot].target = {arg};\n'
            f'    tl_cache[slot].func = {fvar};\n'
            f'    return {fvar};\n'
            '  }'
        )
        return text[:m.start()] + hdr + cache_decl + mid + new_get + text[m.end():]

    patch_file(target, transform, tag='SDK_INDIRECT_CACHE_V1', quiet_miss=True)


def patch_sdk_case_insensitive_saves(sdk: Path):
    """Case-insensitive save lookup in ContentManager for APFS (Autosave.ninjasave vs autosave.ninjasave)."""
    target = sdk / 'src/system/xam/content_manager.cpp'
    if not target.is_file():
        return

    helper = (
        '\nstd::filesystem::path NarutoChildIgnoringCase(\n'
        '    const std::filesystem::path& dir, const std::filesystem::path& name) {\n'
        '  std::filesystem::path exact = dir / name;\n'
        '  std::error_code ec;\n'
        '  if (std::filesystem::exists(exact, ec)) {\n'
        '    return exact;\n'
        '  }\n'
        '  const std::string wanted = name.string();\n'
        '  for (const auto& entry : std::filesystem::directory_iterator(dir, ec)) {\n'
        '    const std::string have = entry.path().filename().string();\n'
        '    if (have.size() == wanted.size() &&\n'
        '        std::equal(have.begin(), have.end(), wanted.begin(), [](char a, char b) {\n'
        '          return std::tolower(static_cast<unsigned char>(a)) ==\n'
        '                 std::tolower(static_cast<unsigned char>(b));\n'
        '        })) {\n'
        '      return entry.path();\n'
        '    }\n'
        '  }\n'
        '  return exact;\n'
        '}\n'
    )

    def transform(text: str) -> str:
        if 'NarutoChildIgnoringCase' in text:
            return text
        old_pkg = 'return package_root / rex::to_path(data.file_name());'
        old_hdr = (
            'return root_path_ / xuid_str / title_id_str / kGameContentHeaderDirName / content_type_str /\n'
            '         final_name;'
        )
        if old_pkg not in text:
            return text
        ns_close = '\n}  // namespace\n'
        if ns_close not in text:
            return text
        hdr_inc = ''
        if '<algorithm>' not in text:
            hdr_inc += '#include <algorithm>\n'
        if '<cctype>' not in text:
            hdr_inc += '#include <cctype>\n'
        updated = text.replace(ns_close, helper + ns_close, 1)
        updated = updated.replace(
            old_pkg,
            'return NarutoChildIgnoringCase(package_root, rex::to_path(data.file_name()));',
            1,
        )
        if old_hdr in updated:
            updated = updated.replace(
                old_hdr,
                'return NarutoChildIgnoringCase(\n'
                '      root_path_ / xuid_str / title_id_str / kGameContentHeaderDirName / content_type_str,\n'
                '      final_name);',
                1,
            )
        return hdr_inc + updated

    patch_file(target, transform, tag='SDK_CASE_INSENSITIVE_SAVES_V1', quiet_miss=True)


def hook_ios_math_hooks(pc: Path, sdk: Path) -> bool:
    """Installs ARM64 NEON matrix-multiply and C++ octree traversal hooks for Naruto default.xex."""
    hook_h = sdk / 'include/rex/hook.h'
    if not hook_h.is_file():
        print('[PATCH][MATH][SKIP] sdk/include/rex/hook.h not found', flush=True)
        return False
    hook_txt = hook_h.read_text(encoding='utf-8', errors='replace')
    if 'REX_HOOK_RAW' not in hook_txt:
        print('[PATCH][MATH][SKIP] REX_HOOK_RAW macro not present in rex/hook.h', flush=True)
        return False

    gen_default = pc / 'app/generated/default'
    if not gen_default.is_dir():
        print('[PATCH][MATH][SKIP] app/generated/default missing', flush=True)
        return False

    required_syms = ('sub_8254EF68', 'sub_825E2838', 'sub_825E24C0', 'sub_825E26B0', 'sub_825E2298', 'sub_825E1EF0', 'sub_8267A970')
    found_syms: set[str] = set()
    for f in sorted(gen_default.glob('*_recomp.*.cpp')):
        txt = f.read_text(encoding='utf-8', errors='replace')
        for sym in required_syms:
            if sym not in found_syms and f'DEFINE_REX_FUNC({sym})' in txt:
                found_syms.add(sym)
        if len(found_syms) == len(required_syms):
            break
    if len(found_syms) != len(required_syms):
        missing = sorted(set(required_syms) - found_syms)
        print(f'[PATCH][MATH][SKIP] Missing expected guest symbols in default.xex: {missing}', flush=True)
        return False

    hooked_targets = ('sub_8254EF68', 'sub_825E2838', 'sub_825E24C0', 'sub_825E26B0', 'sub_825E2298', 'sub_8267A970')
    for src in iter_source_files(pc / 'app/src'):
        if src.name == 'ios_math_hooks.cpp':
            continue
        raw = src.read_text(encoding='utf-8', errors='replace')
        for sym in hooked_targets:
            if re.search(rf'\bREX_HOOK(?:_RAW)?\s*\(\s*{sym}\b', raw):
                print(f'[PATCH][MATH][SKIP] {sym} already hooked in {src.name}', flush=True)
                return False

    dst = pc / 'app/src/ios_math_hooks.cpp'
    dst.write_text(IOS_MATH_HOOKS_CPP, encoding='utf-8')
    cmakelists = pc / 'app/CMakeLists.txt'

    def transform(text: str) -> str:
        if 'src/ios_math_hooks.cpp' in text:
            return text
        return (
            text + '\n'
            'if(IOS)\n'
            '    target_sources(narutorise PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src/ios_math_hooks.cpp")\n'
            'endif()\n'
        )

    patch_file(cmakelists, transform, tag='IOS_MATH_HOOKS_V1', is_cmake=True)
    print('[PATCH][MATH][OK] Installed ARM64 NEON + DrawDistance ios_math_hooks.cpp (sub_8254EF68, sub_825E2838, sub_825E24C0, sub_825E26B0, sub_825E2298, sub_8267A970)', flush=True)
    return True


def _post_codegen_loop_barriers_and_no_volatile(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Paired Apple-Clang-safe loop barriers + non-volatile guest loads/stores."""
    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    if '#define REX_LOAD_U8(x)' not in pch_txt:
        print(f'[POST-CODEGEN][SKIP] {gen_dir.name}: REX_LOAD_U8 anchor missing in {pch_path.name}', flush=True)
        return

    lbl_re = re.compile(r'^(loc_[0-9A-Fa-f]{8}):\s*$')
    goto_re = re.compile(r'goto (loc_[0-9A-Fa-f]{8});')
    only_goto_re = re.compile(r'^\tgoto (loc_[0-9A-Fa-f]{8});$')
    if_goto_re = re.compile(r'^\tif \(.*\) goto (loc_[0-9A-Fa-f]{8});$')
    ret_re = re.compile(r'^\t(?:\{ (?:REX_LEAF_STORE\(\w+, \w+\); )+)?return\b[^;]*;(?: \})?$')
    guest_re = re.compile(r'REX_LOAD|REX_RO_|REX_RAW_ADDR|REX_ADDR|REX_GUEST_CAS|\bbase\b|REX_CALL_INDIRECT_|ppc_trap\(')
    indirect_re = re.compile(r'REX_CALL_INDIRECT_')
    other_call_re = re.compile(r'\b\w+\(ctx, base[,)]')
    barrier_line = '\tREX_LOOP_BARRIER();'

    def needed_headers(body: list[str], headers: dict[str, int]) -> set[str]:
        label_at = {}
        for idx, line in enumerate(body):
            m = lbl_re.match(line)
            if m:
                label_at[m.group(1)] = idx
        last_back = {}
        for idx, line in enumerate(body):
            for tgt in goto_re.findall(line):
                if tgt in headers and label_at.get(tgt, idx + 1) <= idx:
                    last_back[tgt] = idx
        n = len(body)
        succ = [None] * n
        readable = True
        for idx, line in enumerate(body):
            m = only_goto_re.match(line)
            mi = if_goto_re.match(line) if not m else None
            if 'goto' in line and not m and not mi and not line.lstrip().startswith('//'):
                readable = False
                break
            if m:
                succ[idx] = [label_at[m.group(1)]] if m.group(1) in label_at else None
            elif mi:
                succ[idx] = [idx + 1, label_at[mi.group(1)]] if mi.group(1) in label_at else None
            elif ret_re.match(line):
                succ[idx] = []
            else:
                succ[idx] = [idx + 1]
            if succ[idx] is None:
                readable = False
                break
        need = set()
        for header, at in headers.items():
            end = last_back.get(header, at)
            lines_in = [l for l in body[at + 1:end + 1] if not l.lstrip().startswith('//') and l != barrier_line]
            if not any(guest_re.search(l) or other_call_re.search(l) for l in lines_in):
                continue
            if not readable:
                need.add(header)
                continue
            seen = set()
            stack = [at]
            found = False
            while stack and not found:
                cur = stack.pop()
                if cur in seen or cur >= n:
                    continue
                seen.add(cur)
                ln = body[cur]
                if indirect_re.search(ln) and not other_call_re.search(ln) and not ln.lstrip().startswith('//'):
                    continue
                for nxt in succ[cur]:
                    if nxt == at:
                        found = True
                        break
                    stack.append(nxt)
            if found:
                need.add(header)
        return need

    headers_total = barriers_total = changed_files = 0
    for fpath in recomp_files:
        lines = fpath.read_text(encoding='utf-8', errors='replace').split('\n')
        plain = [l for l in lines if l != barrier_line]
        out_lines = []
        i = 0
        n = len(plain)
        while i < n:
            if not plain[i].startswith('DEFINE_REX_FUNC('):
                out_lines.append(plain[i])
                i += 1
                continue
            j = i + 1
            while j < n and plain[j] != '}':
                j += 1
            body = plain[i + 1:j]
            headers, seen = {}, {}
            for k, ln in enumerate(body):
                m = lbl_re.match(ln)
                if m:
                    seen[m.group(1)] = k
                    continue
                for tgt in goto_re.findall(ln):
                    if tgt in seen:
                        headers[tgt] = seen[tgt]
            need = needed_headers(body, headers)
            headers_total += len(headers)
            barriers_total += len(need)
            out_lines.append(plain[i])
            for ln in body:
                out_lines.append(ln)
                m = lbl_re.match(ln)
                if m and m.group(1) in need:
                    out_lines.append(barrier_line)
            i = j
        if out_lines != lines:
            fpath.write_text('\n'.join(out_lines), encoding='utf-8')
            changed_files += 1

    lb_marker = '// NARUTO_IOS_A19_LOOP_BARRIER_V1'
    lb_macro = (
        f'{lb_marker}\n'
        '#ifndef REX_LOOP_BARRIER\n'
        '#define REX_LOOP_BARRIER() __asm__ __volatile__("" ::: "memory")\n'
        '#endif\n'
    )
    if lb_marker not in pch_txt:
        pch_txt = pch_txt.replace('#define REX_LOAD_U8(x)', lb_macro + '#define REX_LOAD_U8(x)', 1)

    nv_changed = 0
    if 'REX_GUEST_VOLATILE' not in pch_txt:
        prefixes = ('#define REX_LOAD_U', '#define REX_STORE_U', '#define REX_LOAD_D_U', '#define REX_STORE_D_U')
        plines = pch_txt.split('\n')
        for idx, ln in enumerate(plines):
            if ln.startswith(prefixes):
                nln = ln.replace('(volatile u', '(REX_GUEST_VOLATILE u')
                if nln != ln:
                    nv_changed += 1
                    plines[idx] = nln
        if nv_changed > 0:
            nv_hdr = (
                '// NARUTO_IOS_A19_NO_VOLATILE_V1\n'
                '#ifndef REX_GUEST_VOLATILE\n'
                '#define REX_GUEST_VOLATILE\n'
                '#endif\n'
            )
            pch_txt = '\n'.join(plines).replace('#define REX_LOAD_U8(x)', nv_hdr + '#define REX_LOAD_U8(x)', 1)

    pch_path.write_text(pch_txt, encoding='utf-8')
    print(
        f'[POST-CODEGEN] {gen_dir.name}: loop_barriers={barriers_total}/{headers_total} '
        f'(files={changed_files}), no_volatile_macros={nv_changed}',
        flush=True,
    )


def _post_codegen_pch_cold_traps_and_neon_shuffles(gen_dir: Path, pch_path: Path):
    txt = pch_path.read_text(encoding='utf-8', errors='replace')
    changed = False

    old_trap = 'inline void ppc_trap(PPCContext& ctx, u8* base, u16 trap_type) {'
    trap_marker = '// NARUTO_IOS_A19_COLD_TRAPS_V1'
    if trap_marker not in txt and txt.count(old_trap) == 1:
        trap_new = (
            f'{trap_marker}\n'
            '#ifndef REX_TRAP_ATTR\n'
            '#define REX_TRAP_ATTR [[gnu::cold, gnu::noinline]]\n'
            '#endif\n'
            'REX_TRAP_ATTR ' + old_trap
        )
        txt = txt.replace(old_trap, trap_new, 1)
        changed = True

    shuf_marker = '// NARUTO_IOS_A19_NEON_SHUFFLES_V1'
    shuf_block = (
        f'{shuf_marker}\n'
        '#if (defined(__aarch64__) || defined(_M_ARM64)) && defined(SIMDE_SHUFFLE_VECTOR_) && !defined(REX_SIMDE_SHUFFLES)\n'
        '#undef simde_mm_shuffle_epi32\n'
        '#define simde_mm_shuffle_epi32(a, imm8)                                                        \\\n'
        '  (__extension__({                                                                             \\\n'
        '    const simde__m128i_private rex_shuffle_a_ = simde__m128i_to_private(a);                    \\\n'
        '    simde__m128i_from_private((simde__m128i_private){                                          \\\n'
        '        .i32 = SIMDE_SHUFFLE_VECTOR_(32, 16, (rex_shuffle_a_).i32, (rex_shuffle_a_).i32,       \\\n'
        '                                     ((imm8)) & 3, ((imm8) >> 2) & 3, ((imm8) >> 4) & 3,       \\\n'
        '                                     ((imm8) >> 6) & 3)});                                     \\\n'
        '  }))\n'
        '#undef simde_mm_permute_ps\n'
        '#define simde_mm_permute_ps(a, imm8)                                                           \\\n'
        '  (__extension__({                                                                             \\\n'
        '    const simde__m128_private rex_permute_a_ = simde__m128_to_private(a);                      \\\n'
        '    simde__m128_from_private((simde__m128_private){                                            \\\n'
        '        .f32 = SIMDE_SHUFFLE_VECTOR_(32, 16, (rex_permute_a_).f32, (rex_permute_a_).f32,       \\\n'
        '                                     ((imm8)) & 3, ((imm8) >> 2) & 3, ((imm8) >> 4) & 3,       \\\n'
        '                                     ((imm8) >> 6) & 3)});                                     \\\n'
        '  }))\n'
        '#endif\n'
    )
    if shuf_marker not in txt and '#define REX_LOAD_U8(x)' in txt:
        txt = txt.replace('#define REX_LOAD_U8(x)', shuf_block + '#define REX_LOAD_U8(x)', 1)
        changed = True

    if changed:
        pch_path.write_text(txt, encoding='utf-8')
        print(f'[POST-CODEGEN] {gen_dir.name}: cold_traps + neon_shuffles applied to {pch_path.name}', flush=True)


def _post_codegen_direct_calls(pc: Path, sdk: Path, gen_dir: Path, recomp_files: list[Path]):
    """Rewrites intra-module unhooked sub_XXXXXXXX(ctx, base); -> __imp__sub_XXXXXXXX(ctx, base);
    so Apple Clang + Full LTO can inline past Darwin's weak musttail thunk."""
    addr_re = re.compile(r'(?<![0-9A-Fa-f])(8[28][0-9A-Fa-f]{6})(?![0-9A-Fa-f])')
    imp_re = re.compile(r'__imp__sub_[0-9A-Fa-f]{8}')
    hooked: set[str] = {'sub_8254EF68', 'sub_825E2838', 'sub_825E24C0', 'sub_825E26B0', 'sub_825E2298', 'sub_8267A970'}

    scan_roots = [
        pc / 'app/src',
        sdk / 'src',
        sdk / 'include',
        pc / 'app/CMakeLists.txt',
        pc / 'app/cmake',
    ]
    for toml in (pc / 'app').glob('*.toml'):
        if not toml.name.endswith('-seeds.toml'):
            scan_roots.append(toml)

    for root_item in scan_roots:
        if root_item.is_file():
            files_to_scan = [root_item]
        elif root_item.is_dir():
            files_to_scan = [
                p for p in root_item.rglob('*')
                if p.is_file() and p.suffix.lower() in ('.c', '.cc', '.cpp', '.cxx', '.h', '.hh', '.hpp', '.inc', '.mm', '.toml', '.cmake', '.txt')
            ]
        else:
            continue
        for sp in files_to_scan:
            raw = sp.read_text(encoding='utf-8', errors='ignore')
            cleaned = imp_re.sub(' ', raw)
            for m in addr_re.findall(cleaned):
                hooked.add('sub_' + m.upper())

    def_re = re.compile(r'^DEFINE_REX_FUNC\((sub_[0-9A-F]{8})\)', re.MULTILINE)
    defined_local: set[str] = set()
    file_texts: dict[Path, str] = {}
    for fpath in recomp_files:
        txt = fpath.read_text(encoding='utf-8', errors='replace')
        file_texts[fpath] = txt
        defined_local.update(def_re.findall(txt))

    call_re = re.compile(r'(?<![\w])sub_([0-9A-F]{8})\(ctx, base\);')
    converted = changed_files = 0
    for fpath, txt in file_texts.items():
        def repl(m: re.Match) -> str:
            nonlocal converted
            sym = 'sub_' + m.group(1)
            if sym in hooked or sym not in defined_local:
                return m.group(0)
            converted += 1
            return f'__imp__{sym}(ctx, base);'

        new_txt = call_re.sub(repl, txt)
        if new_txt != txt:
            fpath.write_text(new_txt, encoding='utf-8')
            changed_files += 1

    print(
        f'[POST-CODEGEN] {gen_dir.name}: direct_calls={converted} in {changed_files} files '
        f'(local_defs={len(defined_local)}, hooked_excluded={len(hooked)})',
        flush=True,
    )


def _post_codegen_guest_cas(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Replaces legacy __sync_bool_compare_and_swap with clean __atomic_compare_exchange_n (ARM64 LSE casal)."""
    old = '__sync_bool_compare_and_swap('
    new = 'REX_GUEST_CAS('
    sites = changed = 0
    for fpath in recomp_files:
        txt = fpath.read_text(encoding='utf-8', errors='replace')
        n = txt.count(old)
        if n:
            fpath.write_text(txt.replace(old, new), encoding='utf-8')
            sites += n
            changed += 1
    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_GUEST_CAS_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_GUEST_CAS\n'
            '#if defined(REX_GUEST_CAS_LEGACY)\n'
            '#define REX_GUEST_CAS(p, e, d) __sync_bool_compare_and_swap((p), (e), (d))\n'
            '#else\n'
            'template <typename T, typename E, typename D>\n'
            '[[gnu::always_inline]] static inline bool RexGuestCas(T* p, E e, D d) noexcept {\n'
            '  T expected = static_cast<T>(e);\n'
            '  return __atomic_compare_exchange_n(p, &expected, static_cast<T>(d), false,\n'
            '                                       __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);\n'
            '}\n'
            '#define REX_GUEST_CAS(p, e, d) RexGuestCas((p), (e), (d))\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(f'[POST-CODEGEN] {gen_dir.name}: guest_cas={sites} in {changed} files', flush=True)


def _post_codegen_vec_byteswap(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Replaces SIMDe pshufb table-lookup byte reversals with native ARM64 NEON vrev64q_u8 + vextq_u8 / vqtbl1q_u8."""
    head = 'simde_mm_shuffle_epi8('
    tail = ', simde_mm_load_si128((simde__m128i*)VectorMaskL))'
    new_bswap = 'REX_BSWAP128('
    new_tbl = 'REX_SHUFFLE_TABLE('
    table_row_re = re.compile(r'^ simde_mm_load_si128\(\(simde__m128i\*\)(&VectorMask[LR]\[.*\])\)$')

    def rewrite_bswap(line: str) -> tuple[str, int]:
        count = start = 0
        while True:
            i = line.find(head, start)
            if i < 0:
                return line, count
            depth = 0
            j = i + len(head) - 1
            while j < len(line):
                c = line[j]
                if c == '(':
                    depth += 1
                elif c == ')':
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            if j >= len(line):
                return line, count
            inner = line[i + len(head):j + 1]
            if inner.endswith(tail):
                line = line[:i] + new_bswap + inner[:-len(tail)] + ')' + line[j + 1:]
                count += 1
                start = i + len(new_bswap)
            else:
                start = i + len(head)

    def rewrite_table(line: str) -> tuple[str, int]:
        count = start = 0
        while True:
            i = line.find(head, start)
            if i < 0:
                return line, count
            depth = 0
            j = i + len(head) - 1
            comma = -1
            while j < len(line):
                c = line[j]
                if c == '(':
                    depth += 1
                elif c == ')':
                    depth -= 1
                    if depth == 0:
                        break
                elif c == ',' and depth == 1:
                    comma = j
                j += 1
            if j >= len(line) or comma < 0:
                return line, count
            m = table_row_re.match(line[comma + 1:j])
            if m:
                line = line[:i] + new_tbl + line[i + len(head):comma] + ', ' + m.group(1) + line[j:]
                count += 1
                start = i + len(new_tbl)
            else:
                start = i + len(head)

    bswaps = tables = changed = 0
    for fpath in recomp_files:
        lines = fpath.read_text(encoding='utf-8', errors='replace').split('\n')
        n = 0
        for k, ln in enumerate(lines):
            if tail in ln:
                lines[k], c = rewrite_bswap(ln)
                bswaps += c
                n += c
            if '&VectorMask' in lines[k] and head in lines[k]:
                lines[k], c = rewrite_table(lines[k])
                tables += c
                n += c
        if n:
            fpath.write_text('\n'.join(lines), encoding='utf-8')
            changed += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_VEC_BYTESWAP_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_BSWAP128\n'
            '#if (defined(__aarch64__) || defined(_M_ARM64)) && defined(SIMDE_ARM_NEON_A64V8_NATIVE) && !defined(REX_BSWAP128_TABLE)\n'
            '[[gnu::always_inline]] static inline simde__m128i RexByteReverse128(simde__m128i v) noexcept {\n'
            '  const uint8x16_t r = vrev64q_u8(simde__m128i_to_neon_u8(v));\n'
            '  return simde__m128i_from_neon_u8(vextq_u8(r, r, 8));\n'
            '}\n'
            '#define REX_BSWAP128(v) RexByteReverse128(v)\n'
            '#else\n'
            '#define REX_BSWAP128(v) simde_mm_shuffle_epi8((v), simde_mm_load_si128((simde__m128i*)VectorMaskL))\n'
            '#endif\n'
            '#endif\n'
            '#ifndef REX_SHUFFLE_TABLE\n'
            '#if (defined(__aarch64__) || defined(_M_ARM64)) && defined(SIMDE_ARM_NEON_A64V8_NATIVE) && !defined(REX_BSWAP128_TABLE)\n'
            '[[gnu::always_inline]] static inline simde__m128i RexShuffleTable(simde__m128i v, const uint8_t* row) noexcept {\n'
            '  return simde__m128i_from_neon_u8(vqtbl1q_u8(simde__m128i_to_neon_u8(v), vld1q_u8(row)));\n'
            '}\n'
            '#define REX_SHUFFLE_TABLE(v, row) RexShuffleTable((v), (row))\n'
            '#else\n'
            '#define REX_SHUFFLE_TABLE(v, row) simde_mm_shuffle_epi8((v), simde_mm_load_si128((simde__m128i*)(row)))\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(f'[POST-CODEGEN] {gen_dir.name}: vec_byteswap={bswaps}, table_shuf={tables} in {changed} files', flush=True)


def _post_codegen_flush_mode_flow(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Eliminates redundant ctx.fpscr.enable/disableFlushMode() checks via control-flow dataflow."""
    ENABLE = 'ctx.fpscr.enableFlushMode();'
    DISABLE = 'ctx.fpscr.disableFlushMode();'
    KNOWN_ON = 'REX_FLUSH_KNOWN_ON();'
    KNOWN_OFF = 'REX_FLUSH_KNOWN_OFF();'
    SET_ON = ('ctx.fpscr.enableFlushModeUnconditional();', KNOWN_ON)
    SET_OFF = ('ctx.fpscr.disableFlushModeUnconditional();', KNOWN_OFF)
    FUNC_RE = re.compile(r'^DEFINE_REX_FUNC\((\w+)\) \{$')
    LABEL_RE = re.compile(r'^(loc_[0-9A-Fa-f]+):$')
    GOTO_RE = re.compile(r'^goto (loc_[0-9A-Fa-f]+);$')
    IFGOTO_RE = re.compile(r'^if \(.*\) goto (loc_[0-9A-Fa-f]+);$')
    RET_RE = re.compile(r'^(?:\{ (?:REX_LEAF_STORE\(\w+, \w+\); )+)?return\b[^;]*;(?: \})?$')
    DIRECT_CALL_RE = re.compile(r'^__imp__(sub_[0-9A-F]{8})\(ctx, base\);$')
    TRAIL_RE = re.compile(r'^(.*?[;{}:])\s*//.*$')
    RESET_RE = re.compile(r'\bctx\s*[,)]|REX_CALL_INDIRECT_FUNC|fpscr|setjmp|longjmp|FlushMode|REX_FLUSH_')
    MODE_RE = re.compile(r'fpscr|FlushMode|REX_FLUSH_')
    STRUCT_RE = re.compile(r'^(?:switch|for|while|do|else|case|default|break|continue|try|catch)\b')
    UNKNOWN, ON, OFF, TOP, ENTRY, KEEP = 0, 1, 2, 3, 4, 5

    def meet(a: int, b: int) -> int:
        if a == TOP:
            return b
        if b == TOP:
            return a
        return a if a == b else UNKNOWN

    class Flow:
        __slots__ = ('idx', 'code', 'ok', 'kind', 'succ', 'preds', 'exits')
        def __init__(self, body: list[str]):
            idx_l, code_l = [], []
            for ii, ln in enumerate(body):
                s = ln.strip()
                if not s or s.startswith('//'):
                    continue
                tm = TRAIL_RE.match(s)
                if tm:
                    s = tm.group(1).rstrip()
                idx_l.append(ii)
                code_l.append(s)
            self.idx = idx_l
            self.code = code_l
            n = len(code_l)
            self.ok = True
            labels = {}
            for k, s in enumerate(code_l):
                lm = LABEL_RE.match(s)
                if lm:
                    if lm.group(1) in labels:
                        self.ok = False
                        return
                    labels[lm.group(1)] = k
            self.kind = [KEEP] * n
            self.succ = [None] * n
            self.exits = []
            forced = False
            for k, s in enumerate(code_l):
                nxt = [k + 1] if k + 1 < n else []
                incomplete = s[-1] not in ';{}:'
                gm = GOTO_RE.match(s)
                igm = IFGOTO_RE.match(s) if not gm else None
                if 'goto' in s and not gm and not igm:
                    self.ok = False
                    return
                if (gm or igm) and (gm or igm).group(1) not in labels:
                    self.ok = False
                    return
                if gm:
                    self.succ[k] = [labels[gm.group(1)]]
                elif igm:
                    self.succ[k] = nxt + [labels[igm.group(1)]]
                elif RET_RE.match(s):
                    self.succ[k] = []
                    self.exits.append(k)
                else:
                    self.succ[k] = nxt
                    if 'return' in s or not nxt:
                        self.exits.append(k)
                cm = DIRECT_CALL_RE.match(s)
                if forced or incomplete:
                    self.kind[k] = UNKNOWN
                elif s == ENABLE or s in SET_ON:
                    self.kind[k] = ON
                elif s == DISABLE or s in SET_OFF:
                    self.kind[k] = OFF
                elif cm:
                    self.kind[k] = ('call', cm.group(1))
                elif RESET_RE.search(s) or STRUCT_RE.match(s) or s[0] == '}' or s[-1] == '{' or (s[-1] == ':' and not LABEL_RE.match(s)):
                    self.kind[k] = UNKNOWN
                forced = incomplete
            self.preds = [[] for _ in range(n)]
            for k in range(n):
                for j in self.succ[k]:
                    self.preds[j].append(k)

        def run(self, entry: int, summaries: dict):
            n = len(self.code)
            kind = [summaries.get(k[1], UNKNOWN) if isinstance(k, tuple) else k for k in self.kind]
            out = [TOP] * n
            inn = [TOP] * n
            changed = True
            while changed:
                changed = False
                for k in range(n):
                    st = entry if k == 0 else TOP
                    for p in self.preds[k]:
                        st = meet(st, out[p])
                    inn[k] = st
                    kk = kind[k]
                    o = st if kk in (KEEP, ENTRY) else kk
                    if o != out[k]:
                        out[k] = o
                        changed = True
            exit_state = TOP
            for k in self.exits:
                exit_state = meet(exit_state, out[k] if kind[k] not in (KEEP, ENTRY) else inn[k])
            return inn, (UNKNOWN if exit_state == TOP else exit_state)

        def proven(self, summaries: dict):
            inn, _ = self.run(UNKNOWN, summaries)
            res = {}
            for k, s in enumerate(self.code):
                if self.kind[k] == UNKNOWN:
                    continue
                if s == ENABLE and inn[k] == ON:
                    res[self.idx[k]] = KNOWN_ON
                elif s == DISABLE and inn[k] == OFF:
                    res[self.idx[k]] = KNOWN_OFF
            return res

    texts: dict[Path, list[str]] = {}
    originals: dict[Path, str] = {}
    with_mode = {}
    plain = {}
    for fpath in recomp_files:
        orig = fpath.read_text(encoding='utf-8', errors='replace')
        originals[fpath] = orig
        lines = orig.split('\n')
        texts[fpath] = lines
        i = 0
        n = len(lines)
        while i < n:
            fm = FUNC_RE.match(lines[i])
            if not fm:
                i += 1
                continue
            name = fm.group(1)
            j = i + 1
            has_mode = False
            other_reset = False
            callees = set()
            while j < n and lines[j] != '}':
                s = lines[j].strip()
                if s and not s.startswith('//'):
                    cm = DIRECT_CALL_RE.match(s)
                    if cm:
                        callees.add(cm.group(1))
                    elif MODE_RE.search(s):
                        has_mode = True
                    elif RESET_RE.search(s):
                        other_reset = True
                j += 1
            if has_mode:
                with_mode[name] = (fpath, i + 1, Flow(lines[i + 1:j]))
            elif not other_reset:
                plain[name] = callees
            i = j + 1

    keeps = set(plain)
    changed = True
    while changed:
        changed = False
        for name in list(keeps):
            if not plain[name] <= keeps:
                keeps.discard(name)
                changed = True
    summaries = {name: KEEP for name in keeps}
    for _ in range(12):
        changed = False
        for name, (_, _, flow) in with_mode.items():
            if not flow.ok:
                continue
            _, ex = flow.run(ENTRY, summaries)
            if ex != summaries.get(name, UNKNOWN):
                summaries[name] = ex
                changed = True
        if not changed:
            break

    proven_total = 0
    written_files = 0
    for name, (fpath, first, flow) in with_mode.items():
        if not flow.ok:
            continue
        prov = flow.proven(summaries)
        if not prov:
            continue
        lines = texts[fpath]
        for k, macro in prov.items():
            ln = lines[first + k]
            lines[first + k] = ln[:len(ln) - len(ln.lstrip())] + macro
        proven_total += len(prov)

    for fpath in recomp_files:
        final_txt = '\n'.join(texts[fpath])
        if final_txt != originals[fpath]:
            fpath.write_text(final_txt, encoding='utf-8')
            written_files += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_FLUSH_FLOW_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_FLUSH_KNOWN_ON\n'
            '#if defined(REX_FLUSH_FLOW_OFF)\n'
            '#define REX_FLUSH_KNOWN_ON() ctx.fpscr.enableFlushMode()\n'
            '#define REX_FLUSH_KNOWN_OFF() ctx.fpscr.disableFlushMode()\n'
            '#else\n'
            '#define REX_FLUSH_KNOWN_ON() ((void)0)\n'
            '#define REX_FLUSH_KNOWN_OFF() ((void)0)\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(f'[POST-CODEGEN] {gen_dir.name}: flush_mode_flow proven={proven_total} (files_written={written_files})', flush=True)


def _post_codegen_float_loads(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Loads big-endian single-precision floats directly into the ARM64 vector unit (ldr s + rev32)."""
    store_re = re.compile(r'^\tREX_STORE(?:_D)?_U32\((.*), (?:ctx\.)?temp\.u32\);$')
    fence_re = re.compile(r'^loc_|\(ctx, base[,)]|REX_CALL_INDIRECT_|REX_LOOP_BARRIER|^DEFINE_REX_FUNC|^\}')
    load_re = re.compile(r'^\t((?:ctx\.)?temp)\.u32 = (REX_LOAD(?:_D)?)_U32\((.*)\);$')
    use_re = re.compile(r'^\t((?:ctx\.)?[fl_]+\d+)\.f64 = double\(((?:ctx\.)?temp)\.f32\);$')

    sites = changed = forwarded = 0
    for fpath in recomp_files:
        lines = fpath.read_text(encoding='utf-8', errors='replace').split('\n')
        out_lines = []
        i = 0
        n = 0
        stored: set[str] = set()
        total = len(lines)
        while i < total:
            ln = lines[i]
            if fence_re.search(ln):
                stored.clear()
            else:
                st = store_re.match(ln)
                if st:
                    stored.add(st.group(1))
            m = load_re.match(ln)
            u = use_re.match(lines[i + 1]) if m and i + 1 < total else None
            if m and u and u.group(2) == m.group(1):
                if m.group(3) in stored:
                    forwarded += 1
                else:
                    out_lines.append(f'\t{u.group(1)}.f64 = double({m.group(2)}_F32({m.group(3)}));')
                    n += 1
                    i += 2
                    continue
            out_lines.append(ln)
            i += 1
        if n:
            fpath.write_text('\n'.join(out_lines), encoding='utf-8')
            sites += n
            changed += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_FLOAT_LOADS_V1'
    if marker not in pch_txt:
        has_phys_off = 'REX_PHYS_HOST_OFFSET' in pch_txt
        addr_expr = '(base + (u32)(x) + REX_PHYS_HOST_OFFSET(x))' if has_phys_off else '(base + (u32)(x))'
        macro = (
            f'{marker}\n'
            '#ifndef REX_LOAD_F32\n'
            '#if (defined(__aarch64__) || defined(_M_ARM64)) && !defined(REX_FLOAT_LOADS_INTEGER)\n'
            '#include <arm_neon.h>\n'
            '[[gnu::always_inline]] static inline float RexFloatFromBigEndian(const void* p) noexcept {\n'
            '  float f;\n'
            '  __builtin_memcpy(&f, p, 4);\n'
            '  const float32x2_t v = vset_lane_f32(f, vdup_n_f32(0.0f), 0);\n'
            '  return vget_lane_f32(vreinterpret_f32_u8(vrev32_u8(vreinterpret_u8_f32(v))), 0);\n'
            '}\n'
            f'#define REX_LOAD_F32(x) RexFloatFromBigEndian({addr_expr})\n'
            '#ifdef REX_ADDR_D\n'
            '#define REX_LOAD_D_F32(r, d) RexFloatFromBigEndian(REX_ADDR_D(r, d))\n'
            '#else\n'
            '#define REX_LOAD_D_F32(r, d) REX_LOAD_F32((u32)(r) + (d))\n'
            '#endif\n'
            '#else\n'
            '#include <bit>\n'
            '#define REX_LOAD_F32(x) std::bit_cast<float>(u32(REX_LOAD_U32(x)))\n'
            '#ifdef REX_LOAD_D_U32\n'
            '#define REX_LOAD_D_F32(r, d) std::bit_cast<float>(u32(REX_LOAD_D_U32(r, d)))\n'
            '#else\n'
            '#define REX_LOAD_D_F32(r, d) REX_LOAD_F32((u32)(r) + (d))\n'
            '#endif\n'
            '#endif\n'
            '#endif\n'
        )
        if '#define REX_MEMORY_SIZE' in pch_txt:
            pch_path.write_text(pch_txt.replace('#define REX_MEMORY_SIZE', macro + '#define REX_MEMORY_SIZE', 1), encoding='utf-8')
        elif '#define REX_LOAD_U8(x)' in pch_txt:
            pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(f'[POST-CODEGEN] {gen_dir.name}: float_loads={sites} in {changed} files (store_fwd_kept={forwarded})', flush=True)


def _post_codegen_loop_locals(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Keeps ctx.<reg> in C++ locals across call-free loops that carry REX_LOOP_BARRIER()."""
    FUNC_RE = re.compile(r'^DEFINE_REX_FUNC\((\w+)\) \{$')
    LABEL_RE = re.compile(r'^(loc_[0-9A-F]{8}):\s*$')
    GOTO_RE = re.compile(r'\bgoto (loc_[0-9A-F]{8});')
    ONLY_GOTO_RE = re.compile(r'^\tgoto loc_[0-9A-F]{8};$')
    RET_RE = re.compile(r'\breturn;')
    REG_RE = re.compile(r'\bctx\.(r\d+|f\d+|v\d+|cr\d|ctr|xer|reserved)\b')
    BARRIER = '\tREX_LOOP_BARRIER();'
    CALL_RE = re.compile(r'\(ctx, base[,)]|REX_CALL_INDIRECT_|ppc_trap\(|\bctx\s*[,)]|ppc_setjmp|ppc_longjmp')
    LEAF_CALL_RE = re.compile(r'\(ctx, base[,)]|REX_CALL_INDIRECT_|ppc_trap\(|\bctx\s*[,)]')
    NAME_RE = re.compile(r'([A-Za-z_][A-Za-z0-9_:]*(?:<[A-Za-z0-9_ ]+>)?)\s*\(')
    KNOWN_RE = re.compile(
        r'^(?:REX_\w+|simde_\w+|__builtin_\w+|rex::ppc::\w+|std::fma|std::atomic_thread_fence|'
        r'std::bit_cast<\w+>|double|float|sqrt|log2f|memset|if|for|switch|sizeof|'
        r'u?int(?:8|16|32|64)_t|u(?:8|16|32|64)|int|short|char|static_cast<[A-Za-z0-9_ ]+>|'
        r'compare(?:<\w+>)?|setFromMask|(?:en|dis)ableFlushMode(?:Unconditional)?|'
        r'flushModeIs(?:On|Off))$'
    )
    DONE_RE = re.compile(r'\bll_(?:r\d|f\d|v\d|cr\d|ctr\b|xer\b|reserved\b)')

    def type_of(reg: str) -> str:
        if reg.startswith('cr'):
            return 'PPCCRRegister'
        if reg == 'xer':
            return 'PPCXERRegister'
        if reg.startswith('v'):
            return 'PPCVRegister'
        return 'PPCRegister'

    def reg_order(reg: str):
        return (re.sub(r'\d', '', reg), int(re.sub(r'\D', '', reg) or 0))

    def is_code(ln: str) -> bool:
        return not ln.lstrip().startswith('//')

    regions_done = funcs_done = regs_done = stubs_done = changed_files = 0

    def convert(body: list[str]) -> list[str] | None:
        nonlocal regions_done, funcs_done, regs_done, stubs_done
        label_at = {}
        for k, ln in enumerate(body):
            lm = LABEL_RE.match(ln)
            if lm:
                label_at[lm.group(1)] = k
        jumps = []
        last_back = {}
        for k, ln in enumerate(body):
            if not is_code(ln):
                continue
            for tgt in GOTO_RE.findall(ln):
                if tgt in label_at:
                    jumps.append((k, label_at[tgt]))
                    if label_at[tgt] <= k:
                        last_back[tgt] = k
        spans = []
        for header, end in last_back.items():
            first = label_at[header]
            if first + 1 >= len(body) or body[first + 1] != BARRIER:
                continue
            code = [l for l in body[first:end + 1] if is_code(l)]
            if any(DONE_RE.search(l) for l in code):
                continue
            if any(CALL_RE.search(l) for l in code):
                continue
            if any(not KNOWN_RE.match(nm) for l in code for nm in NAME_RE.findall(l)):
                continue
            spans.append((first, end))
        spans.sort()
        merged = []
        for first, end in spans:
            if merged and first <= merged[-1][1]:
                merged[-1][1] = max(merged[-1][1], end)
            else:
                merged.append([first, end])
        taken = []
        for first, last in merged:
            if any(first <= t <= last and s > last for s, t in jumps):
                continue
            text = '\n'.join(l for l in body[first:last + 1] if is_code(l))
            regs = sorted({m.group(1) for m in REG_RE.finditer(text)}, key=reg_order)
            if not regs:
                continue
            stored = []
            for r in regs:
                if r[0] in 'rf' and r[1:].isdigit():
                    mentions = re.findall(r'\bctx\.' + r + r'\b(\.\w+)?(\s*(?:[-+*/|&^%]|<<|>>)?=(?!=))?', text)
                    if all(field and not assign for field, assign in mentions) and not re.search(r'&\s*ctx\.' + r + r'\b', text):
                        continue
                stored.append(r)
            taken.append((first, last, regs, stored))
        if not taken:
            return None
        region_of = {}
        for idx_r, (first, last, _, _) in enumerate(taken):
            for k in range(first, last + 1):
                region_of[k] = idx_r

        def sync_in(idx_r):
            return [f'\tREX_LOOP_IN(ll_{r}, ctx.{r});' for r in taken[idx_r][2]] if idx_r is not None else []

        def sync_out(idx_r):
            return [f'\tREX_LOOP_OUT(ll_{r}, ctx.{r});' for r in taken[idx_r][3]] if idx_r is not None else []

        counter = [0]
        def new_label():
            counter[0] += 1
            return f'loc_F{counter[0]:07X}'

        entry_stubs = {idx_r: [] for idx_r in range(len(taken))}
        exit_stubs = {idx_r: [] for idx_r in range(len(taken))}
        made = {}
        lines = list(body)
        for k, l in enumerate(body):
            if not is_code(l):
                continue
            here = region_of.get(k)
            if here is not None:
                l = REG_RE.sub(lambda m: 'll_' + m.group(1), l)

            def jump(m, here=here):
                there = region_of.get(label_at.get(m.group(1), -1))
                if there == here:
                    return m.group(0)
                sync = sync_out(here) + sync_in(there)
                if not sync:
                    return m.group(0)
                key = (here, there, m.group(1))
                if key not in made:
                    made[key] = new_label()
                    (exit_stubs[here] if here is not None else entry_stubs[there]).append(
                        (made[key], sync + [f'\tgoto {m.group(1)};'])
                    )
                return f'goto {made[key]};'

            l = GOTO_RE.sub(jump, l)
            if here is not None and taken[here][3] and RET_RE.search(l):
                key = (here, 'return')
                if key not in made:
                    made[key] = new_label()
                    exit_stubs[here].append((made[key], sync_out(here) + ['\treturn;']))
                l = RET_RE.sub(f'goto {made[key]};', l)
            lines[k] = l

        stubs_done += len(made)
        new_body = []
        for k, l in enumerate(lines):
            here = region_of.get(k)
            if here is not None and k == taken[here][0]:
                if entry_stubs[here]:
                    skip = new_label()
                    new_body.append(f'\tgoto {skip};')
                    for lab, text in entry_stubs[here]:
                        new_body.append(lab + ':')
                        new_body.extend(text)
                    new_body.append(skip + ':')
                new_body.extend(sync_in(here))
            new_body.append(l)
            if here is not None and k == taken[here][1]:
                falls = not ONLY_GOTO_RE.match(body[k])
                if falls:
                    new_body.extend(sync_out(here))
                if exit_stubs[here]:
                    over = new_label() if falls else None
                    if falls:
                        new_body.append(f'\tgoto {over};')
                    for lab, text in exit_stubs[here]:
                        new_body.append(lab + ':')
                        new_body.extend(text)
                    if falls:
                        new_body.append(over + ':')
            if l.strip() == 'REX_FUNC_PROLOGUE();':
                for r in sorted({r for t in taken for r in t[2]}, key=reg_order):
                    new_body.append(f'\tREX_LOOP_LOCAL({type_of(r)}, ll_{r}, ctx.{r});')
        regions_done += len(taken)
        funcs_done += 1
        regs_done += sum(len(t[2]) for t in taken)
        return new_body

    for fpath in recomp_files:
        lines = fpath.read_text(encoding='utf-8', errors='replace').split('\n')
        out_lines = []
        touched = False
        i = 0
        n = len(lines)
        while i < n:
            out_lines.append(lines[i])
            if not FUNC_RE.match(lines[i]):
                i += 1
                continue
            j = i + 1
            while j < n and lines[j] != '}':
                j += 1
            body = lines[i + 1:j]
            i = j
            code_text = '\n'.join(l for l in body if is_code(l))
            nb = None
            if (
                LEAF_CALL_RE.search(code_text)
                and 'setjmp' not in code_text
                and 'longjmp' not in code_text
                and any(l.strip() == 'REX_FUNC_PROLOGUE();' for l in body)
            ):
                nb = convert(body)
            if nb is None:
                out_lines.extend(body)
            else:
                out_lines.extend(nb)
                touched = True
        if touched:
            fpath.write_text('\n'.join(out_lines), encoding='utf-8')
            changed_files += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_LOOP_LOCALS_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_LOOP_LOCAL\n'
            '#if defined(REX_LOOP_LOCALS_OFF)\n'
            '#define REX_LOOP_LOCAL(type, name, reg) type& name = reg\n'
            '#define REX_LOOP_IN(name, reg) ((void)0)\n'
            '#define REX_LOOP_OUT(name, reg) ((void)0)\n'
            '#else\n'
            '#define REX_LOOP_LOCAL(type, name, reg) type name{}\n'
            '#define REX_LOOP_IN(name, reg) name = reg\n'
            '#define REX_LOOP_OUT(name, reg) reg = name\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(
        f'[POST-CODEGEN] {gen_dir.name}: loop_locals regions={regions_done} funcs={funcs_done} '
        f'regs={regs_done} stubs={stubs_done} (files={changed_files})',
        flush=True,
    )


def _post_codegen_leaf_locals(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Keeps ctx.<reg> in C++ locals for entire leaf functions that contain a REX_LOOP_BARRIER()."""
    FUNC_RE = re.compile(r'^DEFINE_REX_FUNC\((\w+)\) \{$')
    REG_RE = re.compile(r'\bctx\.(r\d+|f\d+|v\d+|cr\d|ctr|xer|reserved)\b')
    CALL_RE = re.compile(r'\(ctx, base[,)]|REX_CALL_INDIRECT_|ppc_trap\(|\bctx\s*[,)]')
    RET_RE = re.compile(r'\breturn;')

    def type_of(reg: str) -> str:
        if reg.startswith('cr'):
            return 'PPCCRRegister'
        if reg == 'xer':
            return 'PPCXERRegister'
        if reg.startswith('v'):
            return 'PPCVRegister'
        return 'PPCRegister'

    def reg_order(reg: str):
        return (re.sub(r'\d', '', reg), int(re.sub(r'\D', '', reg) or 0))

    done = regs_total = ro_total = changed_files = 0
    for fpath in recomp_files:
        lines = fpath.read_text(encoding='utf-8', errors='replace').split('\n')
        out_lines = []
        touched = False
        i = 0
        n = len(lines)
        while i < n:
            ln = lines[i]
            out_lines.append(ln)
            if not FUNC_RE.match(ln):
                i += 1
                continue
            j = i + 1
            while j < n and lines[j] != '}':
                j += 1
            body = lines[i + 1:j]
            code = [l for l in body if not l.lstrip().startswith('//')]
            text = '\n'.join(code)
            i = j
            if 'REX_LEAF_LOCAL(' in text:
                out_lines.extend(body)
                continue
            regs = sorted({m.group(1) for m in REG_RE.finditer(text)}, key=reg_order)
            if (
                not regs
                or CALL_RE.search(text)
                or 'REX_LOOP_BARRIER()' not in text
                or 'setjmp' in text
                or 'longjmp' in text
                or re.search(r'\bl_(?:r|f|v|cr)\d', text)
                or not any(l.strip() == 'REX_FUNC_PROLOGUE();' for l in code)
            ):
                out_lines.extend(body)
                continue
            stored = []
            for r in regs:
                if r[0] in 'rf' and r[1:].isdigit():
                    mentions = re.findall(r'\bctx\.' + r + r'\b(\.\w+)?(\s*(?:[-+*/|&^%]|<<|>>)?=(?!=))?', text)
                    if all(field and not assign for field, assign in mentions) and not re.search(r'&\s*ctx\.' + r + r'\b', text):
                        ro_total += 1
                        continue
                stored.append(r)
            sync = ''.join(f' REX_LEAF_STORE(l_{r}, {r});' for r in stored).strip()
            new_body = []
            for l in body:
                if l.lstrip().startswith('//'):
                    new_body.append(l)
                    continue
                l = REG_RE.sub(lambda m: 'l_' + m.group(1), l)
                if sync:
                    l = RET_RE.sub('{ ' + sync + ' return; }', l)
                new_body.append(l)
                if l.strip() == 'REX_FUNC_PROLOGUE();':
                    for r in regs:
                        new_body.append(f'\tREX_LEAF_LOCAL({type_of(r)}, l_{r}, {r});')
            if sync:
                new_body.append('\t' + sync)
            out_lines.extend(new_body)
            done += 1
            regs_total += len(regs)
            touched = True
        if touched:
            fpath.write_text('\n'.join(out_lines), encoding='utf-8')
            changed_files += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_LEAF_LOCALS_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_LEAF_LOCAL\n'
            '#if defined(REX_LEAF_LOCALS_OFF)\n'
            '#define REX_LEAF_LOCAL(type, name, reg) type& name = ctx.reg\n'
            '#define REX_LEAF_STORE(name, reg) ((void)0)\n'
            '#else\n'
            '#define REX_LEAF_LOCAL(type, name, reg) type name = ctx.reg\n'
            '#define REX_LEAF_STORE(name, reg) ctx.reg = name\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(
        f'[POST-CODEGEN] {gen_dir.name}: leaf_locals funcs={done} regs={regs_total} '
        f'(ro_skip={ro_total}, files={changed_files})',
        flush=True,
    )


def _post_codegen_fp_sign_ops(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Rewrites integer sign-bit flips under fneg/fabs/fnabs comments to native ARM64 FP instructions."""
    stmt_re = re.compile(r'^\t([A-Za-z_][\w.]*)\.u64 = ([A-Za-z_][\w.]*)\.u64 (\^|&|\|) (~?)0x8000000000000000;$')
    op_map = {('^', ''): ('REX_FNEG', 'fneg'), ('&', '~'): ('REX_FABS', 'fabs'), ('|', ''): ('REX_FNABS', 'fnabs')}
    total = changed = 0
    for fpath in recomp_files:
        lines = fpath.read_text(encoding='utf-8', errors='replace').split('\n')
        out_lines = []
        n = 0
        for i, ln in enumerate(lines):
            m = stmt_re.match(ln)
            if m:
                entry = op_map.get((m.group(3), m.group(4)))
                if entry and i > 0 and lines[i - 1].strip().split(' ')[:2][-1:] == [entry[1]]:
                    out_lines.append(f'\t{entry[0]}({m.group(1)}, {m.group(2)});')
                    n += 1
                    continue
            out_lines.append(ln)
        if n:
            fpath.write_text('\n'.join(out_lines), encoding='utf-8')
            total += n
            changed += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_FP_SIGN_OPS_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_FNEG\n'
            '#if defined(REX_FP_SIGN_INTEGER)\n'
            '#define REX_FNEG(d, s) ((d).u64 = (s).u64 ^ 0x8000000000000000ull)\n'
            '#define REX_FABS(d, s) ((d).u64 = (s).u64 & ~0x8000000000000000ull)\n'
            '#define REX_FNABS(d, s) ((d).u64 = (s).u64 | 0x8000000000000000ull)\n'
            '#else\n'
            '#define REX_FNEG(d, s) ((d).f64 = -(s).f64)\n'
            '#define REX_FABS(d, s) ((d).f64 = __builtin_fabs((s).f64))\n'
            '#define REX_FNABS(d, s) ((d).f64 = -__builtin_fabs((s).f64))\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(f'[POST-CODEGEN] {gen_dir.name}: fp_sign_ops={total} in {changed} files', flush=True)


def _post_codegen_single_floats(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Computes fadds/fsubs/fmuls/fdivs/fsqrts/frsp directly in float when inputs are proven single-precision."""
    SINGLE_RESULT = {
        'lfs', 'lfsx', 'lfsu', 'lfsux', 'fadds', 'fsubs', 'fmuls', 'fdivs',
        'fsqrts', 'fres', 'fmadds', 'fmsubs', 'fnmadds', 'fnmsubs', 'frsp',
    }
    COPIES = {'fmr', 'fneg', 'fabs', 'fnabs'}
    FWRITE_OTHER = {
        'fadd', 'fsub', 'fmul', 'fdiv', 'fsqrt', 'fmadd', 'fmsub', 'fnmadd', 'fnmsub',
        'fcfid', 'fctid', 'fctidz', 'fctiw', 'fctiwz', 'mffs', 'lfd', 'lfdu', 'lfdux', 'lfdx', 'fsel',
    }
    FALL = (1 << 32) - 1
    FREG_RE = re.compile(r'^f(\d+)$')
    HEAD_RE = re.compile(r'^DEFINE_REX_FUNC\((?:__imp__)?sub_([0-9A-F]{8})\) \{$')
    COMMENT_RE = re.compile(r'^\t// (\S+)[ \t]*(.*)$')
    LABEL_RE = re.compile(r'^loc_([0-9A-F]{8}):')
    STUB_GOTO_RE = re.compile(r'^\s*goto (loc_[0-9A-F]{8});\s*$')
    ANY_GOTO_RE = re.compile(r'\bgoto (loc_[0-9A-F]{8});')
    GOTO_RE = re.compile(r'\bgoto loc_([0-9A-F]{8});')
    CALL_RE = re.compile(r'\b(?:__imp__)?sub_[0-9A-F]{8}\(ctx, base\)|\b\w+\(ctx, base\)|REX_CALL_INDIRECT|REX_PROMOTED|ppc_trap')
    BINARY_RE = re.compile(r'^\t(\S+)\.f64 = double\(float\((\S+)\.f64 ([-+*/]) (\S+)\.f64\)\);$')
    SQRT_RE = re.compile(r'^\t(\S+)\.f64 = double\(float\(sqrt\((\S+)\.f64\)\)\);$')
    FRSP_RE = re.compile(r'^\t(\S+)\.f64 = double\(float\((\S+)\.f64\)\);$')
    MACRO = {'+': 'REX_FADDS', '-': 'REX_FSUBS', '*': 'REX_FMULS', '/': 'REX_FDIVS'}
    OPS = {'fadds': '+', 'fsubs': '-', 'fmuls': '*', 'fdivs': '/'}
    WANTED = tuple(f'\t// {mn} ' for mn in ('fadds', 'fsubs', 'fmuls', 'fdivs', 'fsqrts', 'frsp'))
    HOOK_DECL_RE = re.compile(r'^extern (?:void|bool) (\w+)\(', re.M)
    HOOK_CALL_RE = re.compile(r'^(?:if \()?!?(\w+)\(')

    mid_hooks: set[str] = set()
    for fp in recomp_files:
        mid_hooks.update(HOOK_DECL_RE.findall(fp.read_text(encoding='utf-8', errors='replace')))

    def freg(op: str):
        m = FREG_RE.match(op.strip())
        if not m:
            return None
        v = int(m.group(1))
        return v if v < 32 else None

    def resolve_stubs(lines: list[str]) -> list[str]:
        target = {}
        n = len(lines)
        for i, ln in enumerate(lines):
            lm = LABEL_RE.match(ln)
            if not lm:
                continue
            lab = 'loc_' + lm.group(1)
            for j in range(i + 1, n):
                txt = lines[j]
                if COMMENT_RE.match(txt) or LABEL_RE.match(txt):
                    break
                gm = STUB_GOTO_RE.match(txt)
                if gm:
                    target[lab] = gm.group(1)
                    break
                st = txt.strip()
                if st and not st.startswith(('REX_LOOP_IN(', 'REX_LOOP_OUT(')):
                    break
        if not target:
            return lines

        def final(lab: str) -> str:
            seen = set()
            while lab in target and lab not in seen:
                seen.add(lab)
                lab = target[lab]
            return lab

        return [
            ANY_GOTO_RE.sub(lambda m: f'goto {final(m.group(1))};', ln) if ('goto loc_' in ln and not COMMENT_RE.match(ln)) else ln
            for ln in lines
        ]

    def analyse(body: list[str]):
        lines = resolve_stubs(body)
        guest: list[tuple[str, str]] = []
        chunk_lines: list[list[int]] = []
        chunks: list[list[str]] = []
        labels: dict[str, int] = {}
        pending: list[str] = []
        for k, ln in enumerate(lines):
            lm = LABEL_RE.match(ln)
            if lm:
                pending.append(lm.group(1))
                continue
            cm = COMMENT_RE.match(ln)
            if cm:
                idx = len(guest)
                guest.append((cm.group(1), cm.group(2)))
                chunk_lines.append([])
                chunks.append([])
                for lab in pending:
                    labels[lab] = idx
                pending.clear()
                continue
            if guest:
                chunk_lines[-1].append(k)
                st = ln.strip()
                if st:
                    chunks[-1].append(st)
        n = len(guest)
        for lab in pending:
            labels[lab] = n

        succ: list[list[int]] = [[] for _ in range(n)]
        clobber = [False] * n
        for i, chunk in enumerate(chunks):
            falls = True
            targets: list[str] = []
            joined = ' '.join(chunk)
            if 'switch (' in joined:
                targets.extend(GOTO_RE.findall(joined))
                falls = False
                if CALL_RE.search(joined):
                    clobber[i] = True
            else:
                for ln in chunk:
                    hm = HOOK_CALL_RE.match(ln)
                    if hm and hm.group(1) in mid_hooks:
                        clobber[i] = True
                    if CALL_RE.search(ln):
                        clobber[i] = True
                    gm = GOTO_RE.search(ln)
                    if ln.startswith(('if', '--')):
                        if gm:
                            targets.append(gm.group(1))
                        continue
                    if gm:
                        targets.append(gm.group(1))
                        falls = False
                        break
                    if re.match(r'^(\{.*)?return;( \})?$', ln):
                        falls = False
                        break
            raw = [labels.get(t, n) for t in targets] + ([i + 1] if falls else [])
            succ[i] = sorted(set(s for s in raw if s < n))

        state = [FALL] * n
        if n:
            state[0] = 0
        work = list(range(n))
        queued = [True] * n
        while work:
            i = work.pop()
            queued[i] = False
            st = state[i]
            if clobber[i]:
                out_st = 0
            else:
                mn, ops = guest[i]
                base = mn.rstrip('.')
                parts = [o.strip() for o in ops.split(',')] if ops.strip() else []
                dest = freg(parts[0]) if parts else None
                if dest is None:
                    out_st = st
                else:
                    bit = 1 << dest
                    if base in SINGLE_RESULT:
                        out_st = st | bit
                    elif base in COPIES and len(parts) >= 2 and freg(parts[1]) is not None:
                        out_st = (st | bit) if ((st >> freg(parts[1])) & 1) else (st & ~bit)
                    elif base == 'fsel' and len(parts) == 4 and freg(parts[2]) is not None and freg(parts[3]) is not None:
                        both = ((st >> freg(parts[2])) & 1) and ((st >> freg(parts[3])) & 1)
                        out_st = (st | bit) if both else (st & ~bit)
                    elif base in FWRITE_OTHER:
                        out_st = st & ~bit
                    else:
                        out_st = st & ~bit
            for s in succ[i]:
                if s == 0:
                    continue
                nv = state[s] & out_st
                if nv != state[s]:
                    state[s] = nv
                    if not queued[s]:
                        queued[s] = True
                        work.append(s)
        return guest, chunk_lines, state

    rewritten = changed_files = 0
    for fpath in recomp_files:
        orig = fpath.read_text(encoding='utf-8', errors='replace')
        lines = orig.split('\n')
        edits: dict[int, str] = {}
        i = 0
        n = len(lines)
        while i < n:
            if not HEAD_RE.match(lines[i]):
                i += 1
                continue
            j = i + 1
            while j < n and lines[j] != '}':
                j += 1
            body = lines[i + 1:j]
            if not any(l.startswith(WANTED) for l in body):
                i = j + 1
                continue
            guest, chunk_lines, state = analyse(body)
            for k, (mn, ops) in enumerate(guest):
                base = mn.rstrip('.')
                if base not in OPS and base not in ('fsqrts', 'frsp'):
                    continue
                parts = [o.strip() for o in ops.split(',')]
                sources = [freg(p) for p in parts[1:]]
                if None in sources or not all((state[k] >> s) & 1 for s in sources):
                    continue
                for line_no in chunk_lines[k]:
                    ln = body[line_no]
                    if base in OPS:
                        bm = BINARY_RE.match(ln)
                        if bm and bm.group(3) == OPS[base]:
                            edits[i + 1 + line_no] = f'\t{bm.group(1)}.f64 = {MACRO[bm.group(3)]}({bm.group(2)}.f64, {bm.group(4)}.f64);'
                            rewritten += 1
                    elif base == 'fsqrts':
                        sm = SQRT_RE.match(ln)
                        if sm:
                            edits[i + 1 + line_no] = f'\t{sm.group(1)}.f64 = REX_FSQRTS({sm.group(2)}.f64);'
                            rewritten += 1
                    else:
                        rm = FRSP_RE.match(ln)
                        if rm:
                            edits[i + 1 + line_no] = f'\t{rm.group(1)}.f64 = REX_FRSP_SINGLE({rm.group(2)}.f64);'
                            rewritten += 1
            i = j + 1
        if edits:
            for k, new_ln in edits.items():
                lines[k] = new_ln
            fpath.write_text('\n'.join(lines), encoding='utf-8')
            changed_files += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_SINGLE_FLOATS_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_FADDS\n'
            '#if defined(REX_SINGLE_FLOATS_OFF)\n'
            '#define REX_FADDS(a, b) double(float((a) + (b)))\n'
            '#define REX_FSUBS(a, b) double(float((a) - (b)))\n'
            '#define REX_FMULS(a, b) double(float((a) * (b)))\n'
            '#define REX_FDIVS(a, b) double(float((a) / (b)))\n'
            '#define REX_FSQRTS(a) double(float(sqrt(a)))\n'
            '#define REX_FRSP_SINGLE(a) double(float(a))\n'
            '#else\n'
            '#define REX_FADDS(a, b) double(float(a) + float(b))\n'
            '#define REX_FSUBS(a, b) double(float(a) - float(b))\n'
            '#define REX_FMULS(a, b) double(float(a) * float(b))\n'
            '#define REX_FDIVS(a, b) double(float(a) / float(b))\n'
            '#define REX_FSQRTS(a) double(__builtin_sqrtf(float(a)))\n'
            '#define REX_FRSP_SINGLE(a) (a)\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(f'[POST-CODEGEN] {gen_dir.name}: single_floats={rewritten} in {changed_files} files', flush=True)


def _post_codegen_flush_hoist(gen_dir: Path, recomp_files: list[Path], pch_path: Path):
    """Hoists single-direction loop-header flush-mode checks in front of clean loops (including loop_locals stubs)."""
    ENABLE = 'ctx.fpscr.enableFlushMode();'
    DISABLE = 'ctx.fpscr.disableFlushMode();'
    KNOWN_ON = 'REX_FLUSH_KNOWN_ON();'
    KNOWN_OFF = 'REX_FLUSH_KNOWN_OFF();'
    FUNC_RE = re.compile(r'^DEFINE_REX_FUNC\((\w+)\) \{$')
    LABEL_RE = re.compile(r'^(loc_[0-9A-Fa-f]+):$')
    GOTO_ANY_RE = re.compile(r'\bgoto (loc_[0-9A-Fa-f]+);')
    UNSAFE_RE = re.compile(
        r'\(ctx, base|REX_CALL_INDIRECT|REX_PROMOTED|ppc_trap|\breturn\b|switch \(|setjmp|longjmp|'
        r'Unconditional|storeFromGuest|loadFromHost|restoreGuestBits|mtfsf|mffs|\(ctx\)|\(ctx,|, ctx\)'
    )
    FLOATY_RE = re.compile(r'\.f64|\.f32|simde|_mm_|REX_F[A-Z]|AnyMode|double\(|float\(|f32\[|f64\[')
    STRAIGHT_OK_RE = re.compile(
        r'^(//|REX_LOOP_BARRIER\(\);|REX_LOOP_IN\(|[\w.\[\]]+ = [^;{}?]*;$|REX_FLUSH_KNOWN_(ON|OFF)\(\);)'
    )
    HOIST_TAG = '// ios_flush_hoist'
    hoisted_total = written_files = 0

    def hoist_once(body: list[str]) -> list[str] | None:
        nonlocal hoisted_total
        lines = list(body)
        label_at = {}
        for k, ln in enumerate(lines):
            lm = LABEL_RE.match(ln.strip())
            if lm:
                label_at[lm.group(1)] = k
        gotos: dict[str, list[int]] = {}
        for k, ln in enumerate(lines):
            for t in GOTO_ANY_RE.findall(ln):
                gotos.setdefault(t, []).append(k)
        for lab, h in sorted(label_at.items(), key=lambda x: x[1]):
            back = [k for k in gotos.get(lab, ()) if k > h]
            if not back:
                continue
            end = max(back)
            run = range(h + 1, end + 1)
            run_txt = [lines[k].strip().replace(' ' + HOIST_TAG, '') for k in run]
            if any(UNSAFE_RE.search(t) for t in run_txt if not t.startswith('//')):
                continue
            dirs = set()
            for t in run_txt:
                if t in (DISABLE, KNOWN_OFF, 'REX_FLUSH_HOIST_KNOWN_OFF();'):
                    dirs.add('off')
                elif t in (ENABLE, KNOWN_ON, 'REX_FLUSH_HOIST_KNOWN_ON();'):
                    dirs.add('on')
                elif 'fpscr' in t:
                    dirs.add('other')
            if len(dirs) != 1 or 'other' in dirs:
                continue
            d = dirs.pop()
            check = DISABLE if d == 'off' else ENABLE
            c = None
            for k in run:
                t = lines[k].strip().replace(' ' + HOIST_TAG, '')
                if t == check:
                    c = k
                    break
                if not t or t.startswith('//'):
                    continue
                if not STRAIGHT_OK_RE.match(t) or LABEL_RE.match(t) or 'goto' in t or t.startswith('if') or '{' in t or '}' in t:
                    break
                if FLOATY_RE.search(t):
                    break
            if c is None:
                continue
            inside = set(run) | {h}
            if any(any(g not in inside for g in gotos.get(l2, ())) for l2, k2 in label_at.items() if h < k2 <= end):
                continue
            outside_gotos_to_h = [g for g in gotos.get(lab, ()) if g not in inside]
            stubs = []
            ok = True
            for g in outside_gotos_to_h:
                gl = lines[g].strip()
                if not re.match(r'^goto loc_[0-9A-Fa-f]+;$', gl):
                    ok = False
                    break
                j = g - 1
                while j >= 0 and lines[j].strip().startswith('REX_LOOP_IN('):
                    j -= 1
                if j < 0 or not LABEL_RE.match(lines[j].strip()):
                    ok = False
                    break
                stubs.append(g)
            if not ok:
                continue
            prev = h - 1
            while prev >= 0 and (not lines[prev].strip() or lines[prev].strip().startswith('//')):
                prev -= 1
            falls = prev >= 0 and not re.match(r'^(goto loc_[0-9A-Fa-f]+;|return;|\}.*)$', lines[prev].strip())
            if not falls and not stubs:
                continue
            lines[c] = lines[c].replace(check, f'REX_FLUSH_HOIST_KNOWN_{d.upper()}();')
            ins = []
            if falls:
                j = h
                while j - 1 >= 0 and lines[j - 1].strip().startswith('REX_LOOP_IN('):
                    j -= 1
                ins.append(j)
            ins.extend(stubs)
            for k in sorted(ins, reverse=True):
                lines.insert(k, '\t' + check + ' ' + HOIST_TAG)
            hoisted_total += 1
            return lines
        return None

    for fpath in recomp_files:
        orig = fpath.read_text(encoding='utf-8', errors='replace')
        lines = orig.split('\n')
        out_lines = []
        i = 0
        n = len(lines)
        while i < n:
            fm = FUNC_RE.match(lines[i])
            if not fm:
                out_lines.append(lines[i])
                i += 1
                continue
            j = i + 1
            while j < n and lines[j] != '}':
                j += 1
            body = lines[i + 1:j]
            for _ in range(32):
                nb = hoist_once(body)
                if nb is None:
                    break
                body = nb
            out_lines.append(lines[i])
            out_lines.extend(body)
            i = j
        final_txt = '\n'.join(out_lines)
        if final_txt != orig:
            fpath.write_text(final_txt, encoding='utf-8')
            written_files += 1

    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    marker = '// NARUTO_IOS_A19_FLUSH_HOIST_V1'
    if marker not in pch_txt and '#define REX_LOAD_U8(x)' in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_FLUSH_HOIST_KNOWN_ON\n'
            '#if defined(REX_FLUSH_HOIST_OFF)\n'
            '#define REX_FLUSH_HOIST_KNOWN_ON() ctx.fpscr.enableFlushMode()\n'
            '#define REX_FLUSH_HOIST_KNOWN_OFF() ctx.fpscr.disableFlushMode()\n'
            '#else\n'
            '#define REX_FLUSH_HOIST_KNOWN_ON() REX_FLUSH_KNOWN_ON()\n'
            '#define REX_FLUSH_HOIST_KNOWN_OFF() REX_FLUSH_KNOWN_OFF()\n'
            '#endif\n'
            '#endif\n'
        )
        pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')
    print(f'[POST-CODEGEN] {gen_dir.name}: flush_hoist hoisted={hoisted_total} (files_written={written_files})', flush=True)



def patch_host_sdk_dump_image(sdk: Path) -> bool:
    """Adds REXGLUE_DUMP_IMAGE support to sdk/src/codegen/project_recompiler.cpp BEFORE building host rexglue.
    When REXGLUE_DUMP_IMAGE=<path> is set during `rexglue codegen`, writes the decrypted/decompressed
    entrypoint PE image to <path> and each DLL module to <stem>.<dll_stem><ext> for ro_constants folding."""
    target = sdk / 'src/codegen/project_recompiler.cpp'
    if not target.is_file():
        print('[PATCH][DUMP_IMAGE][SKIP] project_recompiler.cpp not found', flush=True)
        return False
    marker = make_marker('HOST_SDK_DUMP_IMAGE_V1')
    raw = target.read_text(encoding='utf-8', errors='replace')
    if marker in raw or 'REXGLUE_DUMP_IMAGE' in raw:
        return True

    entry_re = re.compile(
        r'(ReportBinaryInfo\s*\(\s*opts\.reporter\s*,\s*entry_display_name\s*,\s*'
        r'\*runtime->kernel_state\(\)->GetExecutableModule\(\)->xex_module\(\)\s*\)\s*;)'
    )
    dll_re = re.compile(
        r'(ReportBinaryInfo\s*\(\s*opts\.reporter\s*,\s*dll_display_name\s*,\s*'
        r'\*userMod->xex_module\(\)\s*\)\s*;)'
    )
    m_entry = entry_re.search(raw)
    if not m_entry:
        print('[PATCH][DUMP_IMAGE][SKIP] Entrypoint ReportBinaryInfo anchor not matched', flush=True)
        return False

    entry_snippet = (
        '\n  if (const char* dump_path = std::getenv("REXGLUE_DUMP_IMAGE"); dump_path && *dump_path) {\n'
        '    const auto* xex = runtime->kernel_state()->GetExecutableModule()->xex_module();\n'
        '    const auto* image = runtime->memory()->TranslateVirtual<const uint8_t*>(xex->base_address());\n'
        '    if (std::FILE* f = std::fopen(dump_path, "wb")) {\n'
        '      std::fwrite(image, 1, xex->image_size(), f);\n'
        '      std::fclose(f);\n'
        '      std::fprintf(stderr, "[rexglue] REXGLUE_DUMP_IMAGE entrypoint %08X+%X -> %s\\n",\n'
        '                   xex->base_address(), xex->image_size(), dump_path);\n'
        '    }\n'
        '  }'
    )
    updated = raw[:m_entry.end()] + entry_snippet + raw[m_entry.end():]

    m_dll = dll_re.search(updated)
    if m_dll:
        dll_snippet = (
            '\n    if (const char* dump_path = std::getenv("REXGLUE_DUMP_IMAGE"); dump_path && *dump_path) {\n'
            '      const auto* xex = userMod->xex_module();\n'
            '      const auto* image = runtime->memory()->TranslateVirtual<const uint8_t*>(xex->base_address());\n'
            '      std::filesystem::path p(dump_path);\n'
            '      p.replace_filename(p.stem().string() + "." +\n'
            '                         std::filesystem::path(dll_display_name).stem().string() +\n'
            '                         p.extension().string());\n'
            '      if (std::FILE* f = std::fopen(p.string().c_str(), "wb")) {\n'
            '        std::fwrite(image, 1, xex->image_size(), f);\n'
            '        std::fclose(f);\n'
            '        std::fprintf(stderr, "[rexglue] REXGLUE_DUMP_IMAGE dll %08X+%X -> %s\\n",\n'
            '                     xex->base_address(), xex->image_size(), p.string().c_str());\n'
            '      }\n'
            '    }'
        )
        updated = updated[:m_dll.end()] + dll_snippet + updated[m_dll.end():]

    hdrs = ''
    for inc in ('<cstdio>', '<cstdlib>', '<filesystem>'):
        if inc not in updated:
            hdrs += f'#include {inc}\n'
    target.write_text(f'{marker}\n{hdrs}{updated}', encoding='utf-8')
    print(f'[PATCH][OK] REXGLUE_DUMP_IMAGE support added to project_recompiler.cpp (dll_hook={bool(m_dll)})', flush=True)
    return True


def _xex_import_records(xex_path: Path) -> set[int]:
    """Reads XEX2 optional header 0x000103FF import record guest addresses so kernel variables in .rdata are never folded."""
    data = xex_path.read_bytes()
    if len(data) < 24 or data[:4] != b'XEX2':
        return set()
    out: set[int] = set()
    hdr_count = struct.unpack_from('>I', data, 20)[0]
    for i in range(hdr_count):
        off = 24 + 8 * i
        if off + 8 > len(data):
            break
        key, value = struct.unpack_from('>II', data, off)
        if key != 0x000103FF or value + 12 > len(data):
            continue
        _, strings, libraries = struct.unpack_from('>III', data, value)
        p = value + 12 + strings
        for _ in range(libraries):
            if p + 40 > len(data):
                break
            size = struct.unpack_from('>I', data, p)[0]
            count = struct.unpack_from('>H', data, p + 38)[0]
            if p + 40 + 4 * count <= len(data):
                out.update(struct.unpack_from(f'>{count}I', data, p + 40))
            p += size
    return out


def _pe_rdata_ranges(image: bytes) -> tuple[list[tuple[int, int]], int]:
    """Returns ([(start_va, end_va)], image_base) for read-only non-code .rdata sections of a PE image dump."""
    if len(image) < 0x40 or image[:2] != b'MZ':
        return [], 0
    pe = struct.unpack_from('<I', image, 0x3C)[0]
    if pe + 24 > len(image) or image[pe:pe + 4] != b'PE\0\0':
        return [], 0
    sections = struct.unpack_from('<H', image, pe + 6)[0]
    opt_size = struct.unpack_from('<H', image, pe + 20)[0]
    base = struct.unpack_from('<I', image, pe + 24 + 28)[0]
    table = pe + 24 + opt_size
    ranges: list[tuple[int, int]] = []
    for i in range(sections):
        off = table + 40 * i
        if off + 40 > len(image):
            break
        name_b, vsize, va, _, _, _, _, _, _, flags = struct.unpack_from('<8sIIIIIIHHI', image, off)
        name = name_b.rstrip(b'\0').decode('latin-1')
        if name == '.rdata' and (flags & 0x40000000) and not (flags & 0x80000000) and not (flags & 0x20000020):
            ranges.append((base + va, base + va + vsize))
    return ranges, base


def _find_case_insensitive(folder: Path, candidates: list[str]) -> Path | None:
    if not folder or not folder.is_dir():
        return None
    by_low = {p.name.lower(): p for p in folder.iterdir() if p.is_file()}
    for cand in candidates:
        hit = by_low.get(cand.lower())
        if hit is not None:
            return hit
    return None


def _post_codegen_ro_constants(gen_dir: Path, recomp_files: list[Path], pch_path: Path,
                               image_path: Path | None, xex_path: Path | None):
    """Folds compile-time .rdata float, double, integer, and 128-bit vector loads into constants on iOS.
    Supports both dform_disp_split (REX_LOAD_D_U32(r.u32, disp)) and standard (REX_LOAD_U32(r.u32 + disp)).
    Excludes XEX2 import records (0x000103FF) so kernel variable addresses stay live memory loads."""
    if not image_path or not image_path.is_file():
        print(f'[POST-CODEGEN] {gen_dir.name}: ro_constants skipped (image dump not found)', flush=True)
        return
    if not xex_path or not xex_path.is_file():
        print(f'[POST-CODEGEN] {gen_dir.name}: ro_constants skipped (XEX missing for import-record filter)', flush=True)
        return

    image = image_path.read_bytes()
    ranges, base = _pe_rdata_ranges(image)
    pch_txt = pch_path.read_text(encoding='utf-8', errors='replace')
    m_base = re.search(r'#define REX_IMAGE_BASE (0x[0-9A-Fa-f]+)', pch_txt)
    m_size = re.search(r'#define REX_IMAGE_SIZE (0x[0-9A-Fa-f]+)', pch_txt)
    if not m_base or not m_size or int(m_base.group(1), 16) != base or int(m_size.group(1), 16) != len(image) or not ranges:
        print(
            f'[POST-CODEGEN] {gen_dir.name}: ro_constants skipped '
            f'(image mismatch: dump_base=0x{base:X} len=0x{len(image):X})',
            flush=True,
        )
        return

    records = _xex_import_records(xex_path)

    def on_record(addr: int, size: int) -> bool:
        return any(((addr + k) & ~3) in records for k in range(size))

    def lookup_const(addr: int, size: int) -> tuple[int, int] | None:
        addr &= 0xFFFFFFFF
        if on_record(addr, size):
            return None
        for start, end in ranges:
            if start <= addr and addr + size <= end:
                off = addr - base
                return addr, int.from_bytes(image[off:off + size], 'big')
        return None

    REGNAME = r'(?:ctx\.)?r\d+'
    CONST_RE = re.compile(r'^\t(' + REGNAME + r')\.s64 = (-?\d+);$')
    ADDI_RE = re.compile(r'^\t(' + REGNAME + r')\.s64 = (' + REGNAME + r')\.s64 \+ (-?\d+);$')
    ORI_RE = re.compile(r'^\t(' + REGNAME + r')\.u64 = (' + REGNAME + r')\.u64 \| (\d+);$')
    # Match both REX_LOAD_D_U32(r.u32, disp) and REX_LOAD_U32(r.u32 + disp) / REX_LOAD_U32(r.u32 - disp)
    ADDR_EXPR = r'(' + REGNAME + r')\.u32(?:,\s*(-?\d+)|\s*\+\s*(-?\d+)|\s*-\s*(\d+))'
    FLOAT_RE = re.compile(r'^\t((?:ctx\.)?temp)\.u32 = REX_LOAD(?:_D)?_U32\(' + ADDR_EXPR + r'\);$')
    FLOAT_USE_RE = re.compile(r'\.f64 = (?:double\((?:ctx\.)?temp\.f32\)|rex::ppc::SingleToDoubleAnyMode\((?:ctx\.)?temp\.u32\));$')
    DOUBLE_RE = re.compile(r'^\t((?:ctx\.)?f\d+)\.u64 = REX_LOAD(?:_D)?_U64\(' + ADDR_EXPR + r'\);$')
    INT_RE = re.compile(r'^\t(' + REGNAME + r')\.u64 = REX_LOAD(?:_D)?_(U8|U16|U32|U64)\(' + ADDR_EXPR + r'\);$')
    EA_SUM_RE = re.compile(r'^\tea = \((' + REGNAME + r')\.u32 \+ (' + REGNAME + r')\.u32\) & ~0xF;$')
    EA_ONE_RE = re.compile(r'^\tea = \((' + REGNAME + r')\.u32\) & ~0xF;$')
    VECTOR_PAT = 'REX_BSWAP128(simde_mm_load_si128((simde__m128i*)REX_RAW_ADDR(ea)))'
    MENTION_RE = re.compile(r'(?<![\w.])(' + REGNAME + r')(?!\d)(\.\w+)?(\s*(?:[-+*/|&^%]|<<|>>)?=(?!=))?')
    CALL_RE = re.compile(r'\(ctx, base[,)]|REX_CALL_INDIRECT_|ppc_trap\(')
    STRUCT_RE = re.compile(r'^\t+(?:switch|for|while|do|else|case|default|try|catch)\b|[{}]\s*$|^\t*\}')
    SIZES = {'U8': 1, 'U16': 2, 'U32': 4, 'U64': 8}

    def parse_disp(d_comma: str | None, d_plus: str | None, d_minus: str | None) -> int:
        if d_comma is not None:
            return int(d_comma)
        if d_plus is not None:
            return int(d_plus)
        return -int(d_minus) if d_minus is not None else 0

    floats = doubles = ints = vectors = changed_files = 0
    for fpath in recomp_files:
        lines = fpath.read_text(encoding='utf-8', errors='replace').split('\n')
        known: dict[str, int] = {}
        ea: int | None = None
        dirty = False
        n = len(lines)
        for i, line in enumerate(lines):
            if not line.startswith('\t'):
                known.clear()
                ea = None
                continue
            if line.startswith('\t//'):
                continue
            if line.startswith('\tea = '):
                ms = EA_SUM_RE.match(line)
                if ms and ms.group(1) in known and ms.group(2) in known:
                    ea = (known[ms.group(1)] + known[ms.group(2)]) & 0xFFFFFFF0
                else:
                    mo = EA_ONE_RE.match(line)
                    ea = (known[mo.group(1)] & 0xFFFFFFF0) if (mo and mo.group(1) in known) else None
                continue
            if ea is not None and VECTOR_PAT in line:
                c = lookup_const(ea, 16)
                if c:
                    lines[i] = line.replace(
                        VECTOR_PAT,
                        f'REX_RO_V128(0x{c[0]:08X}, 0x{c[1] >> 64:016X}ull, 0x{c[1] & 0xFFFFFFFFFFFFFFFF:016X}ull)',
                    )
                    vectors += 1
                    dirty = True
                    line = lines[i]
            mc = CONST_RE.match(line)
            if mc:
                known[mc.group(1)] = int(mc.group(2))
                continue
            ma = ADDI_RE.match(line)
            if ma and ma.group(2) in known:
                known[ma.group(1)] = known[ma.group(2)] + int(ma.group(3))
                continue
            mo = ORI_RE.match(line)
            if mo and mo.group(2) in known:
                known[mo.group(1)] = known[mo.group(2)] | int(mo.group(3))
                continue
            if STRUCT_RE.search(line):
                known.clear()
                ea = None
                continue
            mf = FLOAT_RE.match(line)
            if mf and mf.group(2) in known and i + 1 < n and FLOAT_USE_RE.search(lines[i + 1]):
                disp = parse_disp(mf.group(3), mf.group(4), mf.group(5))
                c = lookup_const(known[mf.group(2)] + disp, 4)
                if c:
                    lines[i] = f'\t{mf.group(1)}.u32 = REX_RO_U32(0x{c[0]:08X}, 0x{c[1]:08X}u);'
                    floats += 1
                    dirty = True
                continue
            md = DOUBLE_RE.match(line)
            if md and md.group(2) in known:
                disp = parse_disp(md.group(3), md.group(4), md.group(5))
                c = lookup_const(known[md.group(2)] + disp, 8)
                if c:
                    lines[i] = f'\t{md.group(1)}.u64 = REX_RO_U64(0x{c[0]:08X}, 0x{c[1]:016X}ull);'
                    doubles += 1
                    dirty = True
                continue
            mi = INT_RE.match(line)
            if mi and mi.group(3) in known:
                disp = parse_disp(mi.group(4), mi.group(5), mi.group(6))
                c = lookup_const(known[mi.group(3)] + disp, SIZES[mi.group(2)])
                if c:
                    suf = 'ull' if mi.group(2) == 'U64' else 'u'
                    lines[i] = f'\t{mi.group(1)}.u64 = REX_RO_{mi.group(2)}(0x{c[0]:08X}, 0x{c[1]:X}{suf});'
                    known[mi.group(1)] = c[1]
                    ints += 1
                    dirty = True
                    continue
            for mm in MENTION_RE.finditer(line):
                if mm.group(1) in known and (mm.group(3) or not mm.group(2)):
                    del known[mm.group(1)]
            if 'REX_LR_READ(' in line:
                for nm in re.findall(r'REX_LR_READ\((' + REGNAME + r')\)', line):
                    known.pop(nm, None)
            if CALL_RE.search(line):
                for nm in [k for k in known if k.startswith('ctx.')]:
                    del known[nm]
        if dirty:
            fpath.write_text('\n'.join(lines), encoding='utf-8')
            changed_files += 1

    marker = '// NARUTO_IOS_A19_RO_CONSTANTS_V1'
    if marker not in pch_txt:
        macro = (
            f'{marker}\n'
            '#ifndef REX_RO_U32\n'
            '#if defined(REX_RO_CONSTANTS_OFF)\n'
            '#define REX_RO_U8(a, v) REX_LOAD_U8(a)\n'
            '#define REX_RO_U16(a, v) REX_LOAD_U16(a)\n'
            '#define REX_RO_U32(a, v) REX_LOAD_U32(a)\n'
            '#define REX_RO_U64(a, v) REX_LOAD_U64(a)\n'
            '#else\n'
            '#define REX_RO_U8(a, v) ((u8)(v))\n'
            '#define REX_RO_U16(a, v) ((u16)(v))\n'
            '#define REX_RO_U32(a, v) ((u32)(v))\n'
            '#define REX_RO_U64(a, v) ((u64)(v))\n'
            '#endif\n'
            '#endif\n'
            '#ifndef REX_RO_V128\n'
            '#if defined(REX_RO_CONSTANTS_OFF)\n'
            '#define REX_RO_V128(a, hi, lo) REX_BSWAP128(simde_mm_load_si128((simde__m128i*)REX_RAW_ADDR(a)))\n'
            '#else\n'
            '#define REX_RO_V128(a, hi, lo) simde_mm_set_epi64x((int64_t)(hi), (int64_t)(lo))\n'
            '#endif\n'
            '#endif\n'
        )
        if '#define REX_MEMORY_SIZE' in pch_txt:
            pch_path.write_text(pch_txt.replace('#define REX_MEMORY_SIZE', macro + '#define REX_MEMORY_SIZE', 1), encoding='utf-8')
        elif '#define REX_LOAD_U8(x)' in pch_txt:
            pch_path.write_text(pch_txt.replace('#define REX_LOAD_U8(x)', macro + '#define REX_LOAD_U8(x)', 1), encoding='utf-8')

    rng_s = ', '.join(f'{a:08X}-{b:08X}' for a, b in ranges)
    print(
        f'[POST-CODEGEN] {gen_dir.name}: ro_constants floats={floats} doubles={doubles} ints={ints} '
        f'vectors={vectors} (rdata={rng_s}, import_records_guarded={len(records)}, files={changed_files})',
        flush=True,
    )


def apply_post_codegen_cpu_opts(pc: Path, sdk: Path, image_dir: Path | None = None, game_dir: Path | None = None):
    """Runs the complete 13-pass Apple A19 / ARM64 post-codegen pipeline across app/generated/* (idempotent, Clang-safe)."""
    gen_root = pc / 'app/generated'
    if not gen_root.is_dir():
        print('[POST-CODEGEN][SKIP] app/generated not found', flush=True)
        return
    print('[POST-CODEGEN] Applying Apple A19 ARM64 MAX CPU 13-pass pipeline (v23.3)...', flush=True)
    for mod_dir in sorted(p for p in gen_root.iterdir() if p.is_dir()):
        recomp_files = sorted(
            f for f in mod_dir.iterdir()
            if f.is_file() and re.match(r'\w+_recomp\.\d+\.cpp$', f.name)
        )
        pchs = sorted(mod_dir.glob('*_pch.h'))
        if not recomp_files or len(pchs) != 1:
            continue
        pch_path = pchs[0]
        if mod_dir.name.lower() == 'default':
            img_p = _find_case_insensitive(image_dir, ['default_image.bin']) if image_dir else None
            xex_p = _find_case_insensitive(game_dir, ['default.xex']) if game_dir else None
        else:
            img_p = _find_case_insensitive(
                image_dir,
                [f'default_image.{mod_dir.name}.bin', f'default_image.{mod_dir.name.upper()}.bin'],
            ) if image_dir else None
            xex_p = _find_case_insensitive(
                game_dir,
                [f'{mod_dir.name}.dll', f'{mod_dir.name}.xex', f'{mod_dir.name.upper()}.dll'],
            ) if game_dir else None
        _post_codegen_loop_barriers_and_no_volatile(mod_dir, recomp_files, pch_path)
        _post_codegen_pch_cold_traps_and_neon_shuffles(mod_dir, pch_path)
        _post_codegen_direct_calls(pc, sdk, mod_dir, recomp_files)
        _post_codegen_guest_cas(mod_dir, recomp_files, pch_path)
        _post_codegen_vec_byteswap(mod_dir, recomp_files, pch_path)
        _post_codegen_flush_mode_flow(mod_dir, recomp_files, pch_path)
        _post_codegen_ro_constants(mod_dir, recomp_files, pch_path, img_p, xex_p)
        _post_codegen_float_loads(mod_dir, recomp_files, pch_path)
        _post_codegen_loop_locals(mod_dir, recomp_files, pch_path)
        _post_codegen_leaf_locals(mod_dir, recomp_files, pch_path)
        _post_codegen_fp_sign_ops(mod_dir, recomp_files, pch_path)
        _post_codegen_single_floats(mod_dir, recomp_files, pch_path)
        _post_codegen_flush_hoist(mod_dir, recomp_files, pch_path)


def apply_ios_patches(root: Path, pc: Path, sdk: Path, plume: Path) -> dict:
    print('[PATCH] Applying iOS + Apple A19 patches (v23.19 FINAL: KONOHA-DRAW-DIST + COMBAT-SAFE-30HZ + MIDPASS-KICK + LOSSLESS-AFBC + MTLHEAP + EARLYZ + RR-SH + A19-CPU-FULL)...', flush=True)
    patch_all_mach_vm(pc, sdk)
    patch_sdl_uikit_window(pc, sdk)
    patch_ios_prohibited_posix(pc)
    patch_platform_posix(pc)
    patch_sdl_pixel_size_sync(pc, sdk)
    patch_present_diag(pc)
    patch_app_entry(pc)
    patch_home_button_mac(pc)
    patch_data_paths(pc)
    patch_plume(pc, plume)
    patch_ios_metal_surface(pc, sdk, plume)
    patch_plume_fps_hook(plume)
    patch_volk_ios(plume)
    patch_app_vulkan_proxy(pc)
    patch_shader_cache(pc)
    patch_sdk_ios(sdk)
    patch_sdk_perm_fz_dn(sdk)
    patch_sdk_heap_bitmap(sdk)
    patch_sdk_physical_pool(sdk)
    patch_sdk_indirect_cache(sdk)
    patch_sdk_case_insensitive_saves(sdk)
    patch_sdk_thread_qos(pc, sdk)
    patch_ios_pacing_and_completion_qos(pc, sdk)
    patch_vulkan_tbdr_and_uma(pc)
    patch_ios_sdl_audio_hook(pc, sdk)
    perf_stubbed = patch_sdk_perf_counters_stub(pc, sdk)
    patch_app_cmake(pc)
    patch_skip_desktop_vulkan_copy(pc, sdk)
    hook_ios_bootstrap(root, pc)
    hook_ios_vpad(root, pc)
    hook_ios_perf_hud(root, pc)
    hook_ios_metal_backend(root, pc)
    patch_ios_menu_polish(pc)
    patch_ios_skip_sentry_and_clean_advanced(pc)
    patch_ios_live_fps_tick(pc)
    patch_ios_native_settings(pc)
    math_hooks = hook_ios_math_hooks(pc, sdk)
    return {'perf_counters_stubbed': perf_stubbed, 'math_hooks_installed': math_hooks}
