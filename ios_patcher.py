#!/usr/bin/env python3
"""Automated idempotent iOS + Apple A19 patcher for Naruto: Rise of a Ninja."""
from pathlib import Path
import re
import shutil

MARKER = '/* NARUTO_IOS_A19_PATCHED */'
CMAKE_MARKER = '# NARUTO_IOS_A19_PATCHED'

MACH_VM_IOS_SHIM = r'''#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <mach/mach.h>
#include <mach/vm_map.h>
static inline kern_return_t mach_vm_region(
    vm_map_t target_task, mach_vm_address_t* address, mach_vm_size_t* size,
    vm_region_flavor_t flavor, vm_region_info_t info,
    mach_msg_type_number_t* infoCnt, mach_port_t* object_name) {
  vm_address_t addr = static_cast<vm_address_t>(*address);
  vm_size_t sz = static_cast<vm_size_t>(*size);
  kern_return_t kr = vm_region_64(target_task, &addr, &sz, flavor, info, infoCnt, object_name);
  *address = static_cast<mach_vm_address_t>(addr);
  *size = static_cast<mach_vm_size_t>(sz);
  return kr;
}
static inline kern_return_t mach_vm_allocate(
    vm_map_t target_task, mach_vm_address_t* address, mach_vm_size_t size, int flags) {
  vm_address_t addr = static_cast<vm_address_t>(*address);
  kern_return_t kr = vm_allocate(target_task, &addr, static_cast<vm_size_t>(size), flags);
  *address = static_cast<mach_vm_address_t>(addr);
  return kr;
}
static inline kern_return_t mach_vm_deallocate(
    vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size) {
  return vm_deallocate(target_task, static_cast<vm_address_t>(address), static_cast<vm_size_t>(size));
}
static inline kern_return_t mach_vm_protect(
    vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size,
    boolean_t set_maximum, vm_prot_t new_protection) {
  return vm_protect(target_task, static_cast<vm_address_t>(address), static_cast<vm_size_t>(size),
                    set_maximum, new_protection);
}
static inline kern_return_t mach_vm_read_overwrite(
    vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size,
    mach_vm_address_t data, mach_vm_size_t* outsize) {
  vm_size_t out = 0;
  kern_return_t kr = vm_read_overwrite(target_task, static_cast<vm_address_t>(address),
                                       static_cast<vm_size_t>(size), static_cast<vm_address_t>(data), &out);
  if (outsize) *outsize = static_cast<mach_vm_size_t>(out);
  return kr;
}
#else
#include <mach/mach_vm.h>
#endif'''

PLUME_IOS_UIKIT_IMPL = r'''
#include "plume_apple.h"

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <cmath>
#include <mutex>

namespace plume {
    RenderDeviceVendor getRenderDeviceVendor(uint64_t registryID) {
        (void)registryID;
        return RenderDeviceVendor(0x106B);
    }

    static void queryIOSWindowAttributes(void* windowHandle, CocoaWindowAttributes& out) {
        CGRect bounds = [[UIScreen mainScreen] bounds];
        CGFloat scale = [[UIScreen mainScreen] nativeScale];
        if (windowHandle) {
            id obj = (__bridge id)windowHandle;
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
            id obj = (__bridge id)windowHandle;
            if ([obj isKindOfClass:[UIWindow class]] && ((UIWindow*)obj).screen) {
                screen = ((UIWindow*)obj).screen;
            }
        }
        int rate = (int)[screen maximumFramesPerSecond];
        return rate > 0 ? rate : 60;
    }

    CocoaWindow::CocoaWindow(void* window)
        : windowHandle(window), cachedRefreshRate(60) {
        cachedAttributes = {0, 0, 0, 0};
        updateWindowAttributesInternal(true);
        updateRefreshRateInternal(true);
    }

    CocoaWindow::~CocoaWindow() {}

    void CocoaWindow::updateWindowAttributesInternal(bool forceSync) {
        auto updateBlock = ^{
            CocoaWindowAttributes attrs{0, 0, 0, 0};
            queryIOSWindowAttributes(windowHandle, attrs);
            std::lock_guard<std::mutex> lock(attributesMutex);
            cachedAttributes = attrs;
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
        auto updateBlock = ^{
            cachedRefreshRate.store(queryIOSRefreshRate(windowHandle));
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
'''


def patch_file(path: Path, transform, marker=MARKER):
    if not path.is_file():
        print(f'[PATCH][SKIP] Missing: {path}', flush=True)
        return
    text = path.read_text()
    if marker in text:
        return
    updated = transform(text)
    if updated != text:
        path.write_text(f'{marker}\n{updated}')
        print(f'[PATCH][OK] {path.name}', flush=True)
    else:
        print(f'[PATCH][WARN] Pattern not matched in {path}', flush=True)


def patch_platform_posix(pc: Path):
    target = pc / 'app/src/gpu/common/platform_posix.cpp'

    def transform(text: str) -> str:
        text = re.sub(
            r'#\s*include\s*[<"]mach/mach_vm\.h[>"]',
            lambda _: MACH_VM_IOS_SHIM,
            text,
        )
        text = text.replace(
            'pthread_set_qos_class_self_np(priority == ThreadPriority::kLowest ? QOS_CLASS_UTILITY : QOS_CLASS_DEFAULT, 0);',
            '#if TARGET_OS_IPHONE\n'
            '  pthread_set_qos_class_self_np(\n'
            '      priority == ThreadPriority::kLowest ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INTERACTIVE, 0);\n'
            '#else\n'
            '  pthread_set_qos_class_self_np(\n'
            '      priority == ThreadPriority::kLowest ? QOS_CLASS_UTILITY : QOS_CLASS_DEFAULT, 0);\n'
            '#endif'
        )
        old_loader = 'void PrepareVulkanLoader() {\n  static std::once_flag once;\n  std::call_once(once, [] {'
        new_loader = (
            'void PrepareVulkanLoader() {\n'
            '  static std::once_flag once;\n'
            '  std::call_once(once, [] {\n'
            '#if TARGET_OS_IPHONE\n'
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
        text = text.replace(old_loader, new_loader)
        return text

    patch_file(target, transform)


def patch_app_entry(pc: Path):
    """Подключает SDL_main.h (UIApplicationMain) и обходит fork-супервизор на iOS."""
    target = pc / 'app/src/app_entry.cpp'

    def transform(text: str) -> str:
        text = text.replace(
            '#include <mach-o/dyld.h>',
            '#include <mach-o/dyld.h>\n'
            '#include <TargetConditionals.h>\n'
            '#if TARGET_OS_IPHONE\n'
            '#include <SDL3/SDL_main.h>\n'
            '#endif'
        )
        text = text.replace(
            'int RunWindowedApp(int argc, char** argv) {\n',
            'int RunWindowedApp(int argc, char** argv) {\n'
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  return RunChildWindowedApp(argc, argv);\n'
            '#endif\n'
        )
        return text

    patch_file(target, transform)


def patch_home_button_mac(pc: Path):
    """На iOS AppKit недоступен — отключаем код home_button_mac.mm под TARGET_OS_IPHONE и логируем его сигнатуры."""
    target = pc / 'app/src/menu/home_button_mac.mm'
    if target.is_file():
        preview = [l for l in target.read_text(errors='replace').splitlines() if '(' in l and not l.strip().startswith('//')][:12]
        if preview:
            print('[PATCH][INFO] home_button_mac.mm signatures preview:\n  ' + '\n  '.join(preview), flush=True)

    def transform(text: str) -> str:
        return (
            '#include <TargetConditionals.h>\n'
            '#if !TARGET_OS_IPHONE\n'
            + text +
            '\n#endif\n'
        )

    patch_file(target, transform)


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

    patch_file(target, transform)


def patch_fork_calls(pc: Path):
    """iOS SDK запрещает fork() на этапе компиляции (API_UNAVAILABLE(ios)). Комментарии не трогаем."""
    fork_repl = (
        '([]() -> pid_t {\n'
        '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
        '  return -1;\n'
        '#else\n'
        '  return ::fork();\n'
        '#endif\n'
        '}())'
    )
    for rel in ('app/src/narutorise_app.h', 'app/src/diagnostics/supervisor.cpp'):
        target = pc / rel

        def transform(text: str) -> str:
            changed = False
            out_lines = []
            for line in text.splitlines(keepends=True):
                stripped = line.lstrip()
                if stripped.startswith(('//', '/*', '*')):
                    out_lines.append(line)
                    continue
                code, sep, comment = line.partition('//')
                if re.search(r'\bfork\s*\(\s*\)', code):
                    code = re.sub(r'\bfork\s*\(\s*\)', lambda _: fork_repl, code)
                    changed = True
                out_lines.append(code + sep + comment)
            if not changed:
                return text
            header = (
                '#if defined(__APPLE__)\n'
                '#include <TargetConditionals.h>\n'
                '#endif\n'
            )
            return header + ''.join(out_lines)

        patch_file(target, transform)


def patch_plume(pc: Path, plume: Path):
    cmake = pc / 'tools/native-renderer/plume-engine.cmake'

    def transform_cmake(text: str) -> str:
        old = (
            '        target_link_libraries(native_renderer_plume_vulkan PUBLIC "-framework Cocoa" "-framework QuartzCore"\n'
            '                              "-framework Metal")'
        )
        new = (
            '        if(IOS)\n'
            '            target_link_libraries(native_renderer_plume_vulkan PUBLIC "-framework UIKit" "-framework Foundation"\n'
            '                                  "-framework QuartzCore" "-framework Metal" "-framework IOSurface")\n'
            '        else()\n'
            '            target_link_libraries(native_renderer_plume_vulkan PUBLIC "-framework Cocoa" "-framework QuartzCore"\n'
            '                                  "-framework Metal")\n'
            '        endif()'
        )
        return text.replace(old, new)

    patch_file(cmake, transform_cmake, marker=CMAKE_MARKER)

    plume_mm = plume / 'plume_apple.mm'

    def transform_mm(text: str) -> str:
        return (
            '#include <TargetConditionals.h>\n'
            '#if !TARGET_OS_IPHONE\n'
            + text +
            '\n#else\n'
            + PLUME_IOS_UIKIT_IMPL +
            '\n#endif\n'
        )

    patch_file(plume_mm, transform_mm)


def patch_volk_ios(plume: Path):
    """Направляет volk на прямой dlopen вшитого MoltenVK.framework на iOS."""
    target = plume / 'contrib/volk/volk.c'

    def transform(text: str) -> str:
        needle = 'module = dlopen("libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);'
        if needle not in text:
            return text
        header = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#endif\n'
        )
        replacement = (
            '#if TARGET_OS_IPHONE\n'
            '\tmodule = dlopen("@executable_path/Frameworks/MoltenVK.framework/MoltenVK", RTLD_NOW | RTLD_LOCAL);\n'
            '\tif (!module)\n'
            '\t\tmodule = dlopen("MoltenVK.framework/MoltenVK", RTLD_NOW | RTLD_LOCAL);\n'
            '\tif (!module)\n'
            '#endif\n'
            '\t' + needle
        )
        return header + text.replace(needle, replacement, 1)

    patch_file(target, transform)


def patch_shader_cache(pc: Path):
    """При кросс-компиляции под iOS использует хостовые macOS shader_compress, smolv_encode и XenosRecomp."""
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

    patch_file(target, transform, marker=CMAKE_MARKER)


def _count_cmake_parens(line: str) -> int:
    """Считает баланс скобок в строке CMake, игнорируя строки в кавычках и #-комментарии."""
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


def _wrap_cmake_commands_if_not_ios(text: str, cmd_names: tuple[str, ...], predicate) -> str:
    """Оборачивает команды CMake в if(NOT IOS)...endif(), если predicate(block) истинен."""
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
            if predicate(block):
                out.append('if(NOT IOS)\n')
                out.append(block)
                if not block.endswith('\n'):
                    out.append('\n')
                out.append('endif()\n')
                i = j
                continue
        out.append(line)
        i += 1
    return ''.join(out)


def patch_sdk_memory_posix(sdk: Path):
    """Заменяет недоступный на iOS <mach/mach_vm.h> на обёртки поверх <mach/vm_map.h>."""
    target = sdk / 'src/core/memory_posix.cpp'

    def transform(text: str) -> str:
        return re.sub(
            r'#\s*include\s*[<"]mach/mach_vm\.h[>"]',
            lambda _: MACH_VM_IOS_SHIM,
            text,
        )

    patch_file(target, transform, marker=f'{MARKER}_MEM_POSIX_V2')


def patch_sdk_ios(sdk: Path):
    """Отключает сборку десктопных vulkan-loader/moltenvk под iOS, разводит out/ios-arm64 и фиксит SDL/Vulkan."""
    patch_sdk_memory_posix(sdk)

    patch_file(
        sdk / 'CMakeLists.txt',
        lambda t: t.replace(
            'set(REX_PLATFORM "mac-arm64")',
            'if(IOS)\n            set(REX_PLATFORM "ios-arm64")\n        else()\n            set(REX_PLATFORM "mac-arm64")\n        endif()'
        ),
        marker=CMAKE_MARKER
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

    patch_file(sdk / 'thirdparty/CMakeLists.txt', transform_thirdparty, marker=CMAKE_MARKER)

    tool_target_re = re.compile(r'(?<![/\w.-])(?:rexcodegen|rexglue)(?![/\w.-])')
    desktop_vk_keywords = ('MoltenVK::MoltenVK', 'Vulkan::Loader', 'MoltenVK_icd.json', 'libvulkan')

    def transform_install(text: str) -> str:
        text = _wrap_cmake_commands_if_not_ios(
            text,
            cmd_names=('set_target_properties', 'get_target_property', 'set_property'),
            predicate=lambda b: bool(tool_target_re.search(b)),
        )
        text = _wrap_cmake_commands_if_not_ios(
            text,
            cmd_names=('install',),
            predicate=lambda b: (
                any(k in b for k in desktop_vk_keywords)
                or (bool(re.search(r'(?i)\bTARGETS\b', b)) and bool(tool_target_re.search(b)))
            ),
        )
        return text

    patch_file(sdk / 'cmake/rexglue_install.cmake', transform_install, marker=f'{CMAKE_MARKER}_V3')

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

    patch_file(sdk / 'src/ui/windowed_app_context_sdl.cpp', transform_sdl_ctx)

    def transform_vk_inst(text: str) -> str:
        needle = 'loader_candidates.emplace_back("libMoltenVK.dylib");'
        if needle not in text:
            return text
        header = '#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n'
        return header + text.replace(
            needle,
            '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
            '  loader_candidates.emplace_back("@executable_path/Frameworks/MoltenVK.framework/MoltenVK");\n'
            '  loader_candidates.emplace_back("MoltenVK.framework/MoltenVK");\n'
            '#endif\n'
            '  loader_candidates.emplace_back("libMoltenVK.dylib");'
        )

    patch_file(sdk / 'src/ui/vulkan/vulkan_instance.cpp', transform_vk_inst)

    def transform_dynlib(text: str) -> str:
        old = (
            '    auto module_path = rex::filesystem::GetExecutableFolder() /\n'
            '                       ("lib" + path.string() + ".dylib");\n'
            '    handle_ = dlopen(module_path.c_str(), flags);\n'
            '    if (handle_) return true;'
        )
        new = (
            '    const auto lib_name = "lib" + path.string() + ".dylib";\n'
            '    for (const auto& candidate : {\n'
            '             rex::filesystem::GetExecutableFolder() / "Frameworks" / lib_name,\n'
            '             rex::filesystem::GetExecutableFolder() / lib_name}) {\n'
            '      handle_ = dlopen(candidate.c_str(), flags);\n'
            '      if (handle_) return true;\n'
            '    }'
        )
        return text.replace(old, new)

    patch_file(sdk / 'src/core/dynlib_posix.cpp', transform_dynlib)


def hook_ios_bootstrap(root: Path, pc: Path):
    """Копирует ios_bootstrap.c в проект и привязывает его к таргету narutorise под iOS."""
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

    patch_file(cmakelists, transform, marker=CMAKE_MARKER)


def apply_ios_patches(root: Path, pc: Path, sdk: Path, plume: Path):
    print('[PATCH] Applying iOS + Apple A19 patches...', flush=True)
    patch_platform_posix(pc)
    patch_app_entry(pc)
    patch_home_button_mac(pc)
    patch_data_paths(pc)
    patch_fork_calls(pc)
    patch_plume(pc, plume)
    patch_volk_ios(plume)
    patch_shader_cache(pc)
    patch_sdk_ios(sdk)
    hook_ios_bootstrap(root, pc)
