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
#import <objc/runtime.h>
#include <cmath>
#include <cstdio>
#include <mutex>
#include <pthread.h>
#include <time.h>
#include <unordered_set>

@interface NarutoIOSMetalView : UIView
@end

@implementation NarutoIOSMetalView
+ (Class)layerClass {
    return [CAMetalLayer class];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat scale = self.contentScaleFactor > 0.0
                        ? self.contentScaleFactor
                        : [[UIScreen mainScreen] nativeScale];
    if (scale <= 0.0) scale = 1.0;
    CAMetalLayer* layer = (CAMetalLayer*)self.layer;
    layer.contentsScale = scale;
    layer.frame = self.bounds;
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
        if (scale <= 0.0) scale = [[UIScreen mainScreen] nativeScale];
        if (scale <= 0.0) scale = 1.0;
        if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) {
            bounds = [[UIScreen mainScreen] bounds];
        }
        layer.contentsScale = scale;
        layer.frame = bounds;
        layer.maximumDrawableCount = 3;
        layer.presentsWithTransaction = NO;
        layer.allowsNextDrawableTimeout = NO;
        CGSize px = CGSizeMake(std::lround(bounds.size.width * scale),
                               std::lround(bounds.size.height * scale));
        if (px.width > 0 && px.height > 0) {
            layer.drawableSize = px;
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
                sub.frame = hostView.bounds;
                sub.contentScaleFactor = scale;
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
        mv.contentScaleFactor = scale;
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
        CGFloat scale = [[UIScreen mainScreen] nativeScale];
        if (windowHandle) {
            id obj = bridgeWindowHandle(windowHandle);
            if ([obj isKindOfClass:[UIWindow class]]) {
                UIWindow* win = (UIWindow*)obj;
                bounds = win.bounds;
                if (win.screen) scale = win.screen.nativeScale;
            } else if ([obj isKindOfClass:[UIView class]]) {
                UIView* view = (UIView*)obj;
                bounds = view.bounds;
                if (view.contentScaleFactor > 0.0) scale = view.contentScaleFactor;
            } else if ([obj isKindOfClass:[CALayer class]]) {
                CALayer* layer = (CALayer*)obj;
                bounds = layer.bounds;
                if (layer.contentsScale > 0.0) scale = layer.contentsScale;
            }
        }
        if (scale <= 0.0) scale = 1.0;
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

    void CocoaWindow::getWindowAttributes(CocoaWindowAttributes* attributes) const {
        if ([NSThread isMainThread]) {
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
            const_cast<CocoaWindow*>(this)->updateWindowAttributesInternal(false);
        }
    }

    int CocoaWindow::getRefreshRate() const {
        if ([NSThread isMainThread]) {
            int rate = queryIOSRefreshRate(windowHandle);
            const_cast<CocoaWindow*>(this)->cachedRefreshRate.store(rate);
            return rate;
        } else {
            int rate = cachedRefreshRate.load();
            const_cast<CocoaWindow*>(this)->updateRefreshRateInternal(false);
            return rate;
        }
    }

    void CocoaWindow::toggleFullscreen() {}
}

extern "C" const void* naruto_ios_ensure_metal_layer(const void* handle) {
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
// Prevents iOS Metal kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted
// (which caused BeginTiling-own-clear-unproved when minimizing / switching apps).
// ============================================================================
namespace {
pthread_mutex_t g_iosGpuMtx = PTHREAD_MUTEX_INITIALIZER;
pthread_cond_t g_iosGpuResumeCond = PTHREAD_COND_INITIALIZER;
pthread_cond_t g_iosGpuIdleCond = PTHREAD_COND_INITIALIZER;
bool g_iosGpuPaused = false;
int g_iosGpuActiveOps = 0;
void (*g_iosGpuWaitIdleFn)(void*) = nullptr;
void* g_iosGpuWaitIdleCtx = nullptr;
bool g_iosLifecycleInstalled = false;
thread_local int g_iosGpuEnterDepth = 0;

static void narutoIOSPauseGpu(const char* reason, bool drainDevice) {
    pthread_mutex_lock(&g_iosGpuMtx);
    const bool wasPaused = g_iosGpuPaused;
    g_iosGpuPaused = true;

    // Wait briefly (up to 350ms) for any currently executing vkQueueSubmit / vkQueuePresentKHR
    // on the render thread to exit cleanly before calling vkDeviceWaitIdle.
    if (g_iosGpuActiveOps > 0) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 350000000L;
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        while (g_iosGpuActiveOps > 0) {
            if (pthread_cond_timedwait(&g_iosGpuIdleCond, &g_iosGpuMtx, &ts) != 0) {
                break;
            }
        }
    }

    const int remainingOps = g_iosGpuActiveOps;
    void (*idleFn)(void*) = g_iosGpuWaitIdleFn;
    void* idleCtx = g_iosGpuWaitIdleCtx;
    if (drainDevice && remainingOps == 0 && idleFn) {
        idleFn(idleCtx);
    }
    pthread_mutex_unlock(&g_iosGpuMtx);

    if (!wasPaused || drainDevice) {
        fprintf(stderr, "[ios_lifecycle] GPU PAUSED (%s, drain=%d, active_ops=%d)\n",
                reason, drainDevice ? 1 : 0, remainingOps);
    }
}

static void narutoIOSResumeGpu(const char* reason) {
    pthread_mutex_lock(&g_iosGpuMtx);
    const bool wasPaused = g_iosGpuPaused;
    g_iosGpuPaused = false;
    pthread_cond_broadcast(&g_iosGpuResumeCond);
    pthread_mutex_unlock(&g_iosGpuMtx);

    if (wasPaused) {
        fprintf(stderr, "[ios_lifecycle] GPU RESUMED (%s)\n", reason);
    }
}

static void narutoIOSEnsureLifecycleObservers(void) {
    pthread_mutex_lock(&g_iosGpuMtx);
    if (g_iosLifecycleInstalled) {
        pthread_mutex_unlock(&g_iosGpuMtx);
        return;
    }
    g_iosLifecycleInstalled = true;
    pthread_mutex_unlock(&g_iosGpuMtx);

    void (^installBlock)(void) = ^{
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationWillResignActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification* note) {
            (void)note;
            narutoIOSPauseGpu("WillResignActive", true);
        }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification* note) {
            (void)note;
            narutoIOSPauseGpu("DidEnterBackground", true);
        }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification* note) {
            (void)note;
            narutoIOSResumeGpu("DidBecomeActive");
        }];
        if (@available(iOS 13.0, *)) {
            [nc addObserverForName:UISceneWillDeactivateNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification* note) {
                (void)note;
                narutoIOSPauseGpu("SceneWillDeactivate", true);
            }];
            [nc addObserverForName:UISceneDidEnterBackgroundNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification* note) {
                (void)note;
                narutoIOSPauseGpu("SceneDidEnterBackground", true);
            }];
            [nc addObserverForName:UISceneDidActivateNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification* note) {
                (void)note;
                narutoIOSResumeGpu("SceneDidActivate");
            }];
        }
        fprintf(stderr, "[ios_lifecycle] Installed UIKit background/foreground GPU pause observers\n");
    };

    if ([NSThread isMainThread]) {
        installBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), installBlock);
    }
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
    narutoIOSEnsureLifecycleObservers();

    const bool isMain = ([NSThread isMainThread] != NO);
    pthread_mutex_lock(&g_iosGpuMtx);
    if (!isMain) {
        while (g_iosGpuPaused) {
            pthread_cond_wait(&g_iosGpuResumeCond, &g_iosGpuMtx);
        }
    }
    ++g_iosGpuActiveOps;
    pthread_mutex_unlock(&g_iosGpuMtx);
}

extern "C" void naruto_ios_gpu_leave(void) {
    if (--g_iosGpuEnterDepth > 0) return;
    if (g_iosGpuEnterDepth < 0) {
        g_iosGpuEnterDepth = 0;
        return;
    }
    pthread_mutex_lock(&g_iosGpuMtx);
    if (g_iosGpuActiveOps > 0) {
        --g_iosGpuActiveOps;
    }
    if (g_iosGpuActiveOps == 0) {
        pthread_cond_broadcast(&g_iosGpuIdleCond);
    }
    pthread_mutex_unlock(&g_iosGpuMtx);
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
                '#include <cstdio>\n'
                '#include <cstring>\n'
                '#endif\n'
            )
            text = prefix + text
        return text

    patch_file(target, transform, tag='PLATFORM_POSIX_V4')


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
        # Срезаем прошлый блок PLUME_UIKIT_V* при инкрементальной сборке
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

    patch_file(plume_mm, transform_mm, tag='PLUME_UIKIT_V8')


def patch_volk_ios(plume: Path):
    target = plume / 'contrib/volk/volk.c'

    def transform(text: str) -> str:
        pat = re.compile(
            r'^([ \t]*)(void\s*\*\s*)?module\s*=\s*dlopen\(\s*"libvulkan\.dylib"\s*,\s*RTLD_NOW\s*\|\s*RTLD_LOCAL\s*\)\s*;',
            re.MULTILINE,
        )
        m = pat.search(text)
        if not m:
            return text
        indent, decl = m.group(1), m.group(2) or ''
        replacement = (
            f'{indent}{decl}module = NULL;\n'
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
        header = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#if TARGET_OS_IPHONE\n'
            '#include <mach-o/dyld.h>\n'
            '#include <stdint.h>\n'
            '#include <stdio.h>\n'
            '#include <string.h>\n'
            '#endif\n'
            '#endif\n'
        )
        return header + text[:m.start()] + replacement + text[m.end():]

    patch_file(target, transform, tag='VOLK_IOS_V4')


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
        # Hook right after `int flags = ...;` inside DynamicLibrary::Load so ALL iOS loads go through rex_ios_try_dlopen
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
        # Fallback: hook the final `handle_ = dlopen(path.c_str(), flags);`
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
            if not extra:
                return text
            return text + '\nif(IOS)\n' + '\n'.join(extra) + '\nendif()\n'
        return (
            text + '\n'
            'if(IOS)\n'
            '    target_sources(narutorise PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src/ios_vpad.mm")\n'
            '    set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/src/ios_vpad.mm" PROPERTIES COMPILE_OPTIONS "-fobjc-arc")\n'
            '    target_link_libraries(narutorise PRIVATE "-framework GameController" "-framework QuartzCore")\n'
            'endif()\n'
        )

    patch_file(cmakelists, transform, tag='IOS_VPAD_V3', is_cmake=True)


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

    for label, base in (('sdk/src', sdk / 'src'), ('app/src', pc / 'app/src')):
        for p in iter_source_files(base):
            txt = p.read_text(errors='replace')
            if 'Failed to load shared library for module' in txt:
                lines = txt.splitlines()
                for idx, line in enumerate(lines):
                    if 'Failed to load shared library for module' in line:
                        lo = max(0, idx - 35)
                        hi = min(len(lines), idx + 15)
                        print(f'[PATCH][MODULE_LOADER_DIAG] {label}/{p.relative_to(base)}:{idx + 1}', flush=True)
                        for ln in range(lo, hi):
                            print(f'  L{ln + 1}: {lines[ln]}', flush=True)
                        break

    plat_posix = pc / 'app/src/gpu/common/platform_posix.cpp'
    if plat_posix.is_file():
        lines = plat_posix.read_text(errors='replace').splitlines()
        for idx, line in enumerate(lines):
            if 'SDL_Metal_CreateView' in line:
                lo = max(0, idx - 15)
                hi = min(len(lines), idx + 35)
                print(f'[PATCH][METAL_VIEW_DIAG] platform_posix.cpp:{idx + 1}', flush=True)
                for ln in range(lo, hi):
                    print(f'  L{ln + 1}: {lines[ln]}', flush=True)
                break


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
            '#include <mutex>\n'
            '#include <utility>\n'
            '#include <vector>\n'
            'extern "C" void naruto_ios_gpu_register_idle_fn(void (*fn)(void*), void* ctx);\n'
            'extern "C" void naruto_ios_gpu_enter(void);\n'
            'extern "C" void naruto_ios_gpu_leave(void);\n'
            'extern "C" __attribute__((weak)) void naruto_ios_note_frame_present(void);\n'
            'namespace {\n'
            'std::mutex& naruto_ios_vk_devices_mtx() {\n'
            '  static std::mutex m;\n'
            '  return m;\n'
            '}\n'
            'std::vector<VkDevice>& naruto_ios_vk_devices() {\n'
            '  static std::vector<VkDevice> v;\n'
            '  return v;\n'
            '}\n'
            'void naruto_ios_vk_wait_all_idle(void*) {\n'
            '  std::vector<VkDevice> devs;\n'
            '  {\n'
            '    std::lock_guard<std::mutex> lk(naruto_ios_vk_devices_mtx());\n'
            '    devs = naruto_ios_vk_devices();\n'
            '  }\n'
            '  for (VkDevice d : devs) {\n'
            '    if (d != VK_NULL_HANDLE && vkDeviceWaitIdle) {\n'
            '      vkDeviceWaitIdle(d);\n'
            '    }\n'
            '  }\n'
            '}\n'
            'template <typename... Args>\n'
            'static inline VkResult naruto_ios_wrap_vkCreateDevice(\n'
            '    VkPhysicalDevice phys, const VkDeviceCreateInfo* ci,\n'
            '    const VkAllocationCallbacks* alloc, VkDevice* outDev) {\n'
            '  VkResult r = vkCreateDevice(phys, ci, alloc, outDev);\n'
            '  if (r == VK_SUCCESS && outDev && *outDev != VK_NULL_HANDLE) {\n'
            '    {\n'
            '      std::lock_guard<std::mutex> lk(naruto_ios_vk_devices_mtx());\n'
            '      auto& devs = naruto_ios_vk_devices();\n'
            '      if (std::find(devs.begin(), devs.end(), *outDev) == devs.end()) {\n'
            '        devs.push_back(*outDev);\n'
            '      }\n'
            '    }\n'
            '    naruto_ios_gpu_register_idle_fn(&naruto_ios_vk_wait_all_idle, nullptr);\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            'static inline void naruto_ios_wrap_vkDestroyDevice(\n'
            '    VkDevice dev, const VkAllocationCallbacks* alloc) {\n'
            '  {\n'
            '    std::lock_guard<std::mutex> lk(naruto_ios_vk_devices_mtx());\n'
            '    auto& devs = naruto_ios_vk_devices();\n'
            '    devs.erase(std::remove(devs.begin(), devs.end(), dev), devs.end());\n'
            '  }\n'
            '  vkDestroyDevice(dev, alloc);\n'
            '}\n'
            'template <typename... Args>\n'
            'static inline VkResult naruto_ios_wrap_vkQueueSubmit(Args&&... args) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  VkResult r = vkQueueSubmit(std::forward<Args>(args)...);\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            'template <typename... Args>\n'
            'static inline VkResult naruto_ios_wrap_vkQueueSubmit2(Args&&... args) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  VkResult r = vkQueueSubmit2(std::forward<Args>(args)...);\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            'template <typename... Args>\n'
            'static inline VkResult naruto_ios_wrap_vkQueuePresentKHR(Args&&... args) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  VkResult r = vkQueuePresentKHR(std::forward<Args>(args)...);\n'
            '  naruto_ios_gpu_leave();\n'
            '  if ((r == VK_SUCCESS || r == VK_SUBOPTIMAL_KHR) && naruto_ios_note_frame_present) {\n'
            '    naruto_ios_note_frame_present();\n'
            '  }\n'
            '  return r;\n'
            '}\n'
            'template <typename... Args>\n'
            'static inline VkResult naruto_ios_wrap_vkAcquireNextImageKHR(Args&&... args) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  VkResult r = vkAcquireNextImageKHR(std::forward<Args>(args)...);\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            'template <typename... Args>\n'
            'static inline VkResult naruto_ios_wrap_vkCreateSwapchainKHR(Args&&... args) {\n'
            '  naruto_ios_gpu_enter();\n'
            '  VkResult r = vkCreateSwapchainKHR(std::forward<Args>(args)...);\n'
            '  naruto_ios_gpu_leave();\n'
            '  return r;\n'
            '}\n'
            '}  // namespace\n'
            '#define vkCreateDevice(...) naruto_ios_wrap_vkCreateDevice(__VA_ARGS__)\n'
            '#define vkDestroyDevice(...) naruto_ios_wrap_vkDestroyDevice(__VA_ARGS__)\n'
            '#define vkQueueSubmit(...) naruto_ios_wrap_vkQueueSubmit(__VA_ARGS__)\n'
            '#define vkQueueSubmit2(...) naruto_ios_wrap_vkQueueSubmit2(__VA_ARGS__)\n'
            '#define vkQueuePresentKHR(...) naruto_ios_wrap_vkQueuePresentKHR(__VA_ARGS__)\n'
            '#define vkAcquireNextImageKHR(...) naruto_ios_wrap_vkAcquireNextImageKHR(__VA_ARGS__)\n'
            '#define vkCreateSwapchainKHR(...) naruto_ios_wrap_vkCreateSwapchainKHR(__VA_ARGS__)\n'
            '#endif\n\n'
        )
        return text[:m.start()] + bridge + text[m.start():]

    patch_file(target, transform, tag='PLUME_LIFECYCLE_AND_FPS_V2', quiet_miss=True)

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


def apply_ios_patches(root: Path, pc: Path, sdk: Path, plume: Path):
    print('[PATCH] Applying iOS + Apple A19 patches...', flush=True)
    patch_all_mach_vm(pc, sdk)
    patch_sdl_uikit_window(pc, sdk)
    patch_ios_prohibited_posix(pc)
    patch_platform_posix(pc)
    patch_present_diag(pc)
    patch_app_entry(pc)
    patch_home_button_mac(pc)
    patch_data_paths(pc)
    patch_plume(pc, plume)
    patch_ios_metal_surface(pc, sdk, plume)
    patch_plume_fps_hook(plume)
    patch_volk_ios(plume)
    patch_shader_cache(pc)
    patch_sdk_ios(sdk)
    patch_app_cmake(pc)
    patch_skip_desktop_vulkan_copy(pc, sdk)
    hook_ios_bootstrap(root, pc)
    hook_ios_vpad(root, pc)
    hook_ios_perf_hud(root, pc)
    audit_ios_hazards(pc, sdk, plume)
