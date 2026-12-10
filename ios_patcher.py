#!/usr/bin/env python3
"""Automated idempotent iOS + Apple A19 patcher for Naruto: Rise of a Ninja."""
from pathlib import Path
import re
import shutil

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
#include <mutex>
#include <pthread.h>
#include <time.h>
#include <unordered_set>

static std::atomic<uint32_t> g_cachedTargetW{0};
static std::atomic<uint32_t> g_cachedTargetH{0};
static std::atomic<float> g_cachedEffScale{1.5f};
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
    // Default cap at 1.5x (1311x603 on iPhone 17): 1.78x fewer pixels than 2.0x ->
    // keeps A19 GPU at ~6-7ms and prevents Thermal: Serious throttling; 100% synced with SDL_GetWindowSizeInPixels.
    return (baseScale > 1.5) ? 1.5 : baseScale;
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
        layer.allowsNextDrawableTimeout = NO;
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
        return rate > 0 ? rate : 60;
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

static void narutoIOSControlAudioForBackground(bool pause) {
    using SdlAudioPauseFn = void (*)(bool);
    static SdlAudioPauseFn sdlPauseFn = nullptr;
    if (!sdlPauseFn) {
        sdlPauseFn = reinterpret_cast<SdlAudioPauseFn>(dlsym(RTLD_DEFAULT, "naruto_ios_pause_sdl_audio"));
    }
    if (sdlPauseFn) {
        sdlPauseFn(pause);
    }

    Class avCls = NSClassFromString(@"AVAudioSession");
    if (!avCls) return;
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    if (![avCls respondsToSelector:sharedSel]) return;
    id session = ((id (*)(id, SEL))objc_msgSend)(avCls, sharedSel);
    if (!session) return;

    NSError* err = nil;
    if (pause) {
        SEL setActiveOptsSel = NSSelectorFromString(@"setActive:withOptions:error:");
        if ([session respondsToSelector:setActiveOptsSel]) {
            ((BOOL (*)(id, SEL, BOOL, NSUInteger, NSError**))objc_msgSend)(
                session, setActiveOptsSel, NO, (NSUInteger)1, &err);
        } else {
            SEL setActiveSel = NSSelectorFromString(@"setActive:error:");
            if ([session respondsToSelector:setActiveSel]) {
                ((BOOL (*)(id, SEL, BOOL, NSError**))objc_msgSend)(session, setActiveSel, NO, &err);
            }
        }
    } else {
        SEL setActiveSel = NSSelectorFromString(@"setActive:error:");
        if ([session respondsToSelector:setActiveSel]) {
            ((BOOL (*)(id, SEL, BOOL, NSError**))objc_msgSend)(session, setActiveSel, YES, &err);
        }
    }
}

static void narutoIOSPauseGpu(const char* reason, bool drainDevice) {
    narutoIOSControlAudioForBackground(true);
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
        narutoIOSPauseGpu("WillResignActive", true);
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
        (void)note;
        narutoIOSPauseGpu("DidEnterBackground", true);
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
            narutoIOSPauseGpu("SceneWillDeactivate", true);
        }];
        [nc addObserverForName:UISceneDidEnterBackgroundNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* note) {
            (void)note;
            narutoIOSPauseGpu("SceneDidEnterBackground", true);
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
    fprintf(stderr, "[ios_lifecycle] Installed SYNCHRONOUS (queue:nil) UIKit GPU & Thermal observers\n");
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
    if (!g_iosLifecycleInstalled.load(std::memory_order_acquire)) {
        narutoIOSEnsureLifecycleObservers();
    }

    g_iosGpuActiveOps.fetch_add(1, std::memory_order_acq_rel);
    if (__builtin_expect(!g_iosGpuPaused.load(std::memory_order_acquire), 1)) {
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
    const int prev = g_iosGpuActiveOps.fetch_sub(1, std::memory_order_acq_rel);
    if (__builtin_expect(prev <= 1 && g_iosGpuWaiterActive.load(std::memory_order_acquire), 0)) {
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
    float eff = 1.5f, native = 3.0f;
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

    patch_file(target, transform, tag='PLATFORM_POSIX_V6')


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

    patch_file(plume_mm, transform_mm, tag='PLUME_UIKIT_V19')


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
        if not inserted[0]:
            updated = updated + snippet
        return updated

    patch_file(cmakelists, transform, tag='APP_CMAKE_IOS_V3', is_cmake=True)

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


def audit_ios_hazards(pc: Path, sdk: Path, plume: Path):
    bad_fw = re.compile(r'\b(?:AppKit|Cocoa|IOKit|Carbon)\b')
    for label, path in (
        ('app/CMakeLists.txt', pc / 'app/CMakeLists.txt'),
        ('plume-engine.cmake', pc / 'tools/native-renderer/plume-engine.cmake'),
        ('plume/CMakeLists.txt', plume / 'CMakeLists.txt'),
        ('sdk/CMakeLists.txt', sdk / 'CMakeLists.txt'),
    ):
        if not path.is_file():
            continue
        hits = [f'L{i}: {l.strip()}' for i, l in enumerate(path.read_text(errors='replace').splitlines(), 1)
                if bad_fw.search(l) and not l.lstrip().startswith('#')]
        if hits:
            print(f'[PATCH][AUDIT] macOS frameworks in {label}: ' + ' | '.join(hits[:8]), flush=True)

    mem_posix = sdk / 'src/core/memory_posix.cpp'
    if mem_posix.is_file():
        mem_txt = mem_posix.read_text(errors='replace')
        mem_hits = [
            f'L{i}: {l.strip()[:120]}'
            for i, l in enumerate(mem_txt.splitlines(), 1)
            if any(k in l for k in ('mmap', 'vm_allocate', 'mach_vm_allocate', '0x100000000', '4ULL', '1024'))
        ]
        if mem_hits:
            print('[PATCH][MEM_AUDIT] memory_posix.cpp: ' + ' | '.join(mem_hits[:6]), flush=True)

    diag_re = re.compile(r'(?:start-failed|Setup screen:|SDL_Vulkan_CreateSurface|SDL_Metal_CreateView|vkCreateMetalSurfaceEXT)')
    for label, base in (('app/src', pc / 'app/src'), ('plume', plume), ('sdk/src', sdk / 'src')):
        for p in iter_source_files(base):
            txt = p.read_text(errors='replace')
            if not diag_re.search(txt):
                continue
            hits = [
                f'L{i}: {l.strip()[:120]}'
                for i, l in enumerate(txt.splitlines(), 1)
                if diag_re.search(l)
            ]
            if hits:
                print(f'[PATCH][DIAG] {label}/{p.relative_to(base)}: ' + ' | '.join(hits[:5]), flush=True)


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
            'extern "C" void naruto_ios_note_frame_present_ns(uint64_t nowNs);\n'
            'extern "C" int naruto_ios_get_thermal_state(void);\n'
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
            'std::atomic<PFN_vkCreateSampler> g_real_vkCreateSampler{nullptr};\n'
            'std::atomic<uint32_t> g_anisoClampLogs{0};\n'
            'std::atomic<uint32_t> g_lastSwapchainW{0};\n'
            'std::atomic<uint32_t> g_lastSwapchainH{0};\n'
            'std::atomic<uint32_t> g_swapchainCreateCount{0};\n'
            'std::atomic<uint32_t> g_suboptimalMaskLogs{0};\n'
            'std::atomic<uint32_t> g_outOfDateLogs{0};\n'
            'std::atomic<int> g_iosFpsCap{-1};\n'
            'std::atomic<int> g_iosThermalGuard{-1};\n'
            'std::atomic<uint64_t> g_pacerNextNs{0};\n'
            'inline void naruto_ios_boost_render_thread_once() {\n'
            '  thread_local bool boosted = false;\n'
            '  if (__builtin_expect(!boosted, 0)) {\n'
            '    boosted = true;\n'
            '    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);\n'
            '  }\n'
            '}\n'
            'int naruto_ios_effective_fps_cap() {\n'
            '  int c = g_iosFpsCap.load(std::memory_order_relaxed);\n'
            '  if (__builtin_expect(c < 0, 0)) {\n'
            '    int defCap = 60;\n'
            '    if (const char* env = std::getenv("NARUTO_IOS_FPS_CAP"); env && env[0]) {\n'
            '      int v = std::atoi(env);\n'
            '      defCap = (v <= 0) ? 0 : std::clamp(v, 20, 120);\n'
            '    }\n'
            '    g_iosFpsCap.compare_exchange_strong(c, defCap, std::memory_order_relaxed);\n'
            '    c = g_iosFpsCap.load(std::memory_order_relaxed);\n'
            '  }\n'
            '  return c;\n'
            '}\n'
            'bool naruto_ios_thermal_guard_enabled() {\n'
            '  int g = g_iosThermalGuard.load(std::memory_order_relaxed);\n'
            '  if (__builtin_expect(g < 0, 0)) {\n'
            '    int defG = 1;\n'
            '    if (const char* env = std::getenv("NARUTO_IOS_THERMAL_GUARD"); env && env[0]) {\n'
            '      defG = (env[0] == \'0\') ? 0 : 1;\n'
            '    }\n'
            '    g_iosThermalGuard.compare_exchange_strong(g, defG, std::memory_order_relaxed);\n'
            '    g = g_iosThermalGuard.load(std::memory_order_relaxed);\n'
            '  }\n'
            '  return g != 0;\n'
            '}\n'
            'float naruto_ios_max_aniso() {\n'
            '  static float cached = -1.0f;\n'
            '  if (__builtin_expect(cached < 0.0f, 0)) {\n'
            '    float defA = 2.0f;\n'
            '    if (const char* env = std::getenv("NARUTO_IOS_MAX_ANISO"); env && env[0]) {\n'
            '      float v = std::strtof(env, nullptr);\n'
            '      if (v >= 0.0f && v <= 16.0f) defA = v;\n'
            '    }\n'
            '    cached = defA;\n'
            '  }\n'
            '  return cached;\n'
            '}\n'
            'void naruto_ios_pace_frame_after_present(uint64_t nowNs) {\n'
            '  int cap = naruto_ios_effective_fps_cap();\n'
            '  if (naruto_ios_thermal_guard_enabled() && (cap == 0 || cap > 40)) {\n'
            '    const int therm = naruto_ios_get_thermal_state();\n'
            '    if (therm >= 3) {\n'
            '      cap = 30;\n'
            '    } else if (therm == 2) {\n'
            '      cap = 40;\n'
            '    }\n'
            '  }\n'
            '  if (cap <= 0 || cap >= 120) {\n'
            '    g_pacerNextNs.store(0, std::memory_order_relaxed);\n'
            '    return;\n'
            '  }\n'
            '  const uint64_t intervalNs = 1000000000ULL / static_cast<uint64_t>(cap);\n'
            '  const uint64_t nextNs = g_pacerNextNs.load(std::memory_order_relaxed);\n'
            '  if (nextNs == 0 || nowNs >= nextNs + intervalNs) {\n'
            '    g_pacerNextNs.store(nowNs + intervalNs, std::memory_order_relaxed);\n'
            '    return;\n'
            '  }\n'
            '  if (nowNs < nextNs) {\n'
            '    const uint64_t remNs = nextNs - nowNs;\n'
            '    if (remNs > 350000ULL) {\n'
            '      const uint64_t sleepNs = remNs - 350000ULL;\n'
            '      struct timespec ts;\n'
            '      ts.tv_sec = static_cast<time_t>(sleepNs / 1000000000ULL);\n'
            '      ts.tv_nsec = static_cast<long>(sleepNs % 1000000000ULL);\n'
            '      nanosleep(&ts, nullptr);\n'
            '    }\n'
            '  }\n'
            '  const uint64_t afterNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '  const uint64_t advNs = nextNs + intervalNs;\n'
            '  g_pacerNextNs.store((afterNs > advNs) ? (afterNs + intervalNs) : advNs, std::memory_order_relaxed);\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkCreateSampler(\n'
            '    VkDevice device, const VkSamplerCreateInfo* pCreateInfo,\n'
            '    const VkAllocationCallbacks* pAllocator, VkSampler* pSampler) {\n'
            '  auto fn = g_real_vkCreateSampler.load(std::memory_order_acquire);\n'
            '  if (!fn) return VK_ERROR_DEVICE_LOST;\n'
            '  if (pCreateInfo && pCreateInfo->anisotropyEnable) {\n'
            '    const float maxA = naruto_ios_max_aniso();\n'
            '    if (maxA <= 1.0f || pCreateInfo->maxAnisotropy > maxA) {\n'
            '      VkSamplerCreateInfo mod = *pCreateInfo;\n'
            '      if (maxA <= 1.0f) {\n'
            '        mod.anisotropyEnable = VK_FALSE;\n'
            '        mod.maxAnisotropy = 1.0f;\n'
            '      } else {\n'
            '        mod.maxAnisotropy = maxA;\n'
            '      }\n'
            '      const uint32_t n = g_anisoClampLogs.fetch_add(1, std::memory_order_relaxed) + 1;\n'
            '      if (n <= 4u) {\n'
            '        std::fprintf(stderr, "[ios_gpu_opt] Clamped sampler anisotropy %.1fx -> %.1fx (#%u)\\n",\n'
            '                     pCreateInfo->maxAnisotropy, mod.maxAnisotropy, n);\n'
            '      }\n'
            '      return fn(device, &mod, pAllocator, pSampler);\n'
            '    }\n'
            '  }\n'
            '  return fn(device, pCreateInfo, pAllocator, pSampler);\n'
            '}\n'
            '#if defined(VK_KHR_swapchain)\n'
            'std::atomic<PFN_vkQueuePresentKHR> g_real_vkQueuePresentKHR{nullptr};\n'
            'std::atomic<PFN_vkAcquireNextImageKHR> g_real_vkAcquireNextImageKHR{nullptr};\n'
            'std::atomic<PFN_vkCreateSwapchainKHR> g_real_vkCreateSwapchainKHR{nullptr};\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_3)\n'
            'std::atomic<PFN_vkQueueSubmit2> g_real_vkQueueSubmit2{nullptr};\n'
            '#endif\n'
            '#if defined(VK_KHR_synchronization2)\n'
            'std::atomic<PFN_vkQueueSubmit2KHR> g_real_vkQueueSubmit2KHR{nullptr};\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_2)\n'
            'std::atomic<PFN_vkWaitSemaphores> g_real_vkWaitSemaphores{nullptr};\n'
            '#endif\n'
            '#if defined(VK_KHR_timeline_semaphore)\n'
            'std::atomic<PFN_vkWaitSemaphoresKHR> g_real_vkWaitSemaphoresKHR{nullptr};\n'
            '#endif\n'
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
            '  float eff = 1.5f, nat = 3.0f;\n'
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
            '  auto fn = g_real_vkQueueSubmit.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, submitCount, pSubmits, fence) : VK_ERROR_DEVICE_LOST;\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '#if defined(VK_VERSION_1_3)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueueSubmit2(\n'
            '    VkQueue queue, uint32_t submitCount, const VkSubmitInfo2* pSubmits, VkFence fence) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  auto fn = g_real_vkQueueSubmit2.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, submitCount, pSubmits, fence) : VK_ERROR_DEVICE_LOST;\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_KHR_synchronization2)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueueSubmit2KHR(\n'
            '    VkQueue queue, uint32_t submitCount, const VkSubmitInfo2KHR* pSubmits, VkFence fence) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  auto fn = g_real_vkQueueSubmit2KHR.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, submitCount, pSubmits, fence) : VK_ERROR_DEVICE_LOST;\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '#endif\n'
            '#if defined(VK_KHR_swapchain)\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkQueuePresentKHR(\n'
            '    VkQueue queue, const VkPresentInfoKHR* pPresentInfo) {\n'
            '  naruto_ios_boost_render_thread_once();\n'
            '  naruto_ios_gpu_enter();\n'
            '  auto fn = g_real_vkQueuePresentKHR.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(queue, pPresentInfo) : VK_ERROR_DEVICE_LOST;\n'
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
            '    const uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);\n'
            '    naruto_ios_note_frame_present_ns(nowNs);\n'
            '    naruto_ios_pace_frame_after_present(nowNs);\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            'VKAPI_ATTR VkResult VKAPI_CALL naruto_ios_proxy_vkAcquireNextImageKHR(\n'
            '    VkDevice device, VkSwapchainKHR swapchain, uint64_t timeout,\n'
            '    VkSemaphore semaphore, VkFence fence, uint32_t* pImageIndex) {\n'
            '  if (__builtin_expect(naruto_ios_gpu_is_paused(), 0)) naruto_ios_gpu_wait_if_paused();\n'
            '  auto fn = g_real_vkAcquireNextImageKHR.load(std::memory_order_acquire);\n'
            '  VkResult r = fn ? fn(device, swapchain, timeout, semaphore, fence, pImageIndex) : VK_ERROR_DEVICE_LOST;\n'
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
            '  float effScale = 1.5f, nativeScale = 3.0f;\n'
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
            '    VkResult r = fn(device, fenceCount, pFences, waitAll, timeout);\n'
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
            '    VkResult r = fn(device, pWaitInfo, timeout);\n'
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
            '    VkResult r = fn(device, pWaitInfo, timeout);\n'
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
            '  if (std::strcmp(pName, "vkCreateSampler") == 0) {\n'
            '    g_real_vkCreateSampler.store(reinterpret_cast<PFN_vkCreateSampler>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkCreateSampler);\n'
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
            '#if defined(VK_VERSION_1_3)\n'
            '  if (std::strcmp(pName, "vkQueueSubmit2") == 0) {\n'
            '    g_real_vkQueueSubmit2.store(reinterpret_cast<PFN_vkQueueSubmit2>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkQueueSubmit2);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_KHR_synchronization2)\n'
            '  if (std::strcmp(pName, "vkQueueSubmit2KHR") == 0) {\n'
            '    g_real_vkQueueSubmit2KHR.store(reinterpret_cast<PFN_vkQueueSubmit2KHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkQueueSubmit2KHR);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_VERSION_1_2)\n'
            '  if (std::strcmp(pName, "vkWaitSemaphores") == 0) {\n'
            '    g_real_vkWaitSemaphores.store(reinterpret_cast<PFN_vkWaitSemaphores>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkWaitSemaphores);\n'
            '  }\n'
            '#endif\n'
            '#if defined(VK_KHR_timeline_semaphore)\n'
            '  if (std::strcmp(pName, "vkWaitSemaphoresKHR") == 0) {\n'
            '    g_real_vkWaitSemaphoresKHR.store(reinterpret_cast<PFN_vkWaitSemaphoresKHR>(realFn), std::memory_order_release);\n'
            '    return reinterpret_cast<PFN_vkVoidFunction>(&naruto_ios_proxy_vkWaitSemaphoresKHR);\n'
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
            '    std::fprintf(stderr, "[ios_lifecycle] Installed global Vulkan proc proxy over %p\\n", real_gipa_void);\n'
            '  }\n'
            '  return proxyPtr;\n'
            '}\n'
            'extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_fps_cap(int fps) {\n'
            '  const int clean = (fps <= 0) ? 0 : std::clamp(fps, 20, 120);\n'
            '  g_iosFpsCap.store(clean, std::memory_order_relaxed);\n'
            '  g_pacerNextNs.store(0, std::memory_order_relaxed);\n'
            '  std::fprintf(stderr, "[ios_pacer] FPS cap set to %d\\n", clean);\n'
            '}\n'
            'extern "C" __attribute__((visibility("default"), used)) int naruto_ios_get_fps_cap(void) {\n'
            '  return naruto_ios_effective_fps_cap();\n'
            '}\n'
            'extern "C" __attribute__((visibility("default"), used)) void naruto_ios_set_thermal_guard(bool enabled) {\n'
            '  g_iosThermalGuard.store(enabled ? 1 : 0, std::memory_order_relaxed);\n'
            '  g_pacerNextNs.store(0, std::memory_order_relaxed);\n'
            '  std::fprintf(stderr, "[ios_thermal] Thermal guard set to %d\\n", enabled ? 1 : 0);\n'
            '}\n'
            'extern "C" __attribute__((visibility("default"), used)) bool naruto_ios_get_thermal_guard(void) {\n'
            '  return naruto_ios_thermal_guard_enabled();\n'
            '}\n'
            '#endif\n\n'
        )
        return text[:m.start()] + bridge + text[m.start():]

    patch_file(target, transform, tag='PLUME_LIFECYCLE_AND_FPS_V11', quiet_miss=True)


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
        'static inline SDL_AudioDeviceID naruto_ios_open_audio_dev(\n'
        '    SDL_AudioDeviceID devid, const SDL_AudioSpec* spec) {\n'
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

            patch_file(p, transform, tag='IOS_SDL_AUDIO_LIFECYCLE_V1', quiet_miss=True)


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
        '  return std::strstr(name, "gpu")    || std::strstr(name, "GPU")    ||\n'
        '         std::strstr(name, "render") || std::strstr(name, "Render") ||\n'
        '         std::strstr(name, "present")|| std::strstr(name, "Present")||\n'
        '         std::strstr(name, "vulkan") || std::strstr(name, "Vulkan") ||\n'
        '         std::strstr(name, "plume")  || std::strstr(name, "Plume");\n'
        '}\n'
        'static inline bool naruto_ios_is_bg_thread_name(const char* name) {\n'
        '  if (!name) return false;\n'
        '  return std::strstr(name, "shader") || std::strstr(name, "Shader") ||\n'
        '         std::strstr(name, "cache")  || std::strstr(name, "Cache")  ||\n'
        '         std::strstr(name, "log")    || std::strstr(name, "Log")    ||\n'
        '         std::strstr(name, "vfs")    || std::strstr(name, "VFS");\n'
        '}\n'
        'static inline int naruto_ios_pthread_setname_np(const char* name) {\n'
        '  if (naruto_ios_is_render_thread_name(name)) {\n'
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

    for base in (sdk / 'src', pc / 'app/src'):
        for p in iter_source_files(base):
            if p.suffix.lower() not in ('.cpp', '.cc', '.cxx', '.mm'):
                continue
            if p.name in ('ios_vpad.mm', 'ios_perf_hud.mm', 'plume_apple.mm'):
                continue
            raw = p.read_text(errors='replace')

            if 'pthread_set_qos_class_self_np' in raw and 'QOS_CLASS_DEFAULT' in raw:
                def transform_qos(t: str) -> str:
                    hdr = (
                        '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n'
                        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
                        '#define NARUTO_IOS_THREAD_QOS QOS_CLASS_USER_INTERACTIVE\n'
                        '#else\n'
                        '#define NARUTO_IOS_THREAD_QOS QOS_CLASS_DEFAULT\n'
                        '#endif\n'
                    )
                    updated, ch = _replace_code_lines(t, qos_re, lambda _: 'NARUTO_IOS_THREAD_QOS')
                    return (hdr + updated) if ch else t

                patch_file(p, transform_qos, tag='SDK_THREAD_QOS_IOS_V3', quiet_miss=True)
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

                patch_file(p, transform_pthreads, tag='IOS_PTHREAD_QOS_BOOST_V4', quiet_miss=True)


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


def apply_ios_patches(root: Path, pc: Path, sdk: Path, plume: Path) -> dict:
    print('[PATCH] Applying iOS + Apple A19 patches (v12.5 MAXCOOL (THERMAL_GUARD + ANISO_CLAMP + RENDER_QOS + PACER + COREHAPTICS))...', flush=True)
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
    patch_sdk_thread_qos(pc, sdk)
    patch_ios_sdl_audio_hook(pc, sdk)
    perf_stubbed = patch_sdk_perf_counters_stub(pc, sdk)
    patch_app_cmake(pc)
    patch_skip_desktop_vulkan_copy(pc, sdk)
    hook_ios_bootstrap(root, pc)
    hook_ios_vpad(root, pc)
    hook_ios_perf_hud(root, pc)
    return {'perf_counters_stubbed': perf_stubbed}
