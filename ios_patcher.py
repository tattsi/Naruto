#!/usr/bin/env python3
"""Automated idempotent iOS + Apple A19 patcher for Naruto: Rise of a Ninja."""
from pathlib import Path
import re
import shutil

MARKER = '/* NARUTO_IOS_A19_PATCHED */'
CMAKE_MARKER = '# NARUTO_IOS_A19_PATCHED'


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


def patch_platform_posix(pc: Path):
    target = pc / 'app/src/gpu/common/platform_posix.cpp'

    def transform(text: str) -> str:
        # 1. mach_vm.h отсутствует в iOS SDK
        text = text.replace(
            '#include <mach/mach_vm.h>',
            '#include <TargetConditionals.h>\n'
            '#if !TARGET_OS_IPHONE\n'
            '#include <mach/mach_vm.h>\n'
            '#endif'
        )

        # 2. A19 QoS: прибиваем горячие потоки к P-ядрам, фоновые к E-ядрам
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

        # 3. vm_read_overwrite вместо mach_vm_read_overwrite на 64-bit iOS
        old_vm = (
            '  mach_vm_size_t read = 0;\n'
            '  const kern_return_t result = mach_vm_read_overwrite(mach_task_self(), page, 1, mach_vm_address_t(&byte), &read);'
        )
        new_vm = (
            '#if TARGET_OS_IPHONE\n'
            '  vm_size_t read = 0;\n'
            '  const kern_return_t result = vm_read_overwrite(mach_task_self(), vm_address_t(page), 1, vm_address_t(&byte), &read);\n'
            '#else\n'
            '  mach_vm_size_t read = 0;\n'
            '  const kern_return_t result = mach_vm_read_overwrite(mach_task_self(), page, 1, mach_vm_address_t(&byte), &read);\n'
            '#endif'
        )
        text = text.replace(old_vm, new_vm)

        # 4. На iOS напрямую грузим динамический MoltenVK.framework без macOS Vulkan Loader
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


def patch_data_paths(pc: Path):
    target = pc / 'app/src/data_paths.cpp'

    def transform(text: str) -> str:
        header_add = (
            '#if defined(__APPLE__)\n'
            '#include <TargetConditionals.h>\n'
            '#include <cstdlib>\n'
            '#endif\n'
        )
        text = header_add + text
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
        return text.replace(old_apple, new_apple)

    patch_file(target, transform)


def patch_fork_calls(pc: Path):
    """iOS SDK запрещает fork() на этапе компиляции (API_UNAVAILABLE(ios))."""
    for rel in ('app/src/narutorise_app.h', 'app/src/diagnostics/supervisor.cpp'):
        target = pc / rel

        def transform(text: str) -> str:
            if 'fork()' not in text:
                return text
            header = (
                '#if defined(__APPLE__)\n'
                '#include <TargetConditionals.h>\n'
                '#endif\n'
            )
            text = header + text
            return re.sub(
                r'\bfork\s*\(\s*\)',
                '([]() -> pid_t {\n'
                '#if defined(__APPLE__) && TARGET_OS_IPHONE\n'
                '  return -1;\n'
                '#else\n'
                '  return ::fork();\n'
                '#endif\n'
                '}())',
                text
            )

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
        if 'Cocoa/Cocoa.h' not in text and 'AppKit/AppKit.h' not in text:
            return text
        text = '#include <TargetConditionals.h>\n' + text
        text = text.replace(
            '#import <Cocoa/Cocoa.h>',
            '#if TARGET_OS_IPHONE\n#import <UIKit/UIKit.h>\n#else\n#import <Cocoa/Cocoa.h>\n#endif'
        )
        text = text.replace(
            '#import <AppKit/AppKit.h>',
            '#if TARGET_OS_IPHONE\n#import <UIKit/UIKit.h>\n#else\n#import <AppKit/AppKit.h>\n#endif'
        )
        return text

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


def patch_sdk_ios_vulkan(sdk: Path):
    """Пропускает сборку десктопного macOS MoltenVK при таргете iOS (используем готовый MoltenVK.framework)."""
    for rel in ('thirdparty/moltenvk/CMakeLists.txt', 'thirdparty/moltenvk/Common/CMakeLists.txt'):
        target = sdk / rel

        def transform(text: str) -> str:
            return (
                'if(IOS)\n'
                '  message(STATUS "[iOS] Skipping bundled macOS MoltenVK build")\n'
                '  return()\n'
                'endif()\n'
                + text
            )

        patch_file(target, transform, marker=CMAKE_MARKER)

    # Логируем все упоминания MoltenVK / AppKit / Cocoa в CMake самого SDK для быстрой диагностики
    patterns = re.compile(r'(moltenvk|appkit|cocoa|iokit)', re.IGNORECASE)
    for cmake_file in [sdk / 'CMakeLists.txt', sdk / 'thirdparty/CMakeLists.txt',
                       *sorted((sdk / 'cmake').glob('*.cmake'))]:
        if not cmake_file.is_file():
            continue
        for lineno, line in enumerate(cmake_file.read_text().splitlines(), 1):
            if patterns.search(line):
                print(f'[SDK-SCAN] {cmake_file.relative_to(sdk)}:{lineno}: {line.strip()}', flush=True)


def patch_sdk_dynlib(sdk: Path):
    """Разрешаем поиск гостевых .dylib модулей (libnarutorise_ai2c.dylib) внутри Frameworks/."""
    target = sdk / 'src/core/dynlib_posix.cpp'

    def transform(text: str) -> str:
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

    patch_file(target, transform)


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
    patch_data_paths(pc)
    patch_fork_calls(pc)
    patch_plume(pc, plume)
    patch_volk_ios(plume)
    patch_sdk_ios_vulkan(sdk)
    patch_sdk_dynlib(sdk)
    hook_ios_bootstrap(root, pc)
