#!/usr/bin/env python3
"""Self-contained max-optimized Apple A19 / iOS (ARM64) builder for Naruto: Rise of a Ninja."""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tarfile
import urllib.request
import zipfile

from ios_patcher import apply_ios_patches

ROOT = Path(__file__).resolve().parent
BUILD = ROOT / 'build-ios'
MACOS_PORT = BUILD / 'naruto-rise-macos'
GAME_DIR = BUILD / 'game'
MOLTENVK_DIR = BUILD / 'moltenvk'
PC = BUILD / 'upstream/naruto-rise-recomp'
PS5 = BUILD / 'upstream/naruto-ps5'
SDK = PC / 'sdk'
PLUME = BUILD / 'upstream/plume'
IPA = ROOT / 'dist/NarutoRise-A19.ipa'
AUDIT_OUT = ROOT / 'dist/ios_audit.txt'

ENV = dict(os.environ)
if 'DEVELOPER_DIR' not in ENV and Path('/Applications/Xcode.app/Contents/Developer').is_dir():
    ENV['DEVELOPER_DIR'] = '/Applications/Xcode.app/Contents/Developer'
ENV['CPM_SOURCE_CACHE'] = str(BUILD / 'dependencies')
ENV['CCACHE_DIR'] = str(BUILD / 'ccache')
ENV['CCACHE_MAXSIZE'] = '2G'
ENV['CCACHE_SLOPPINESS'] = 'pch_defines,time_macros,include_file_mtime'


def run(*args, cwd=ROOT):
    print('+', ' '.join(map(str, args)), flush=True)
    subprocess.run(list(map(str, args)), cwd=cwd, env=ENV, check=True)


def detect_best_apple_cpu():
    """Выбирает максимально свежий -mcpu под A19, который знает текущий Xcode."""
    for cpu in ('apple-a19', 'apple-a18', 'apple-a17', 'apple-a16', 'apple-a15'):
        res = subprocess.run(
            ['xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios18.0',
             f'-mcpu={cpu}', '-x', 'c', '-c', '/dev/null', '-o', '/dev/null'],
            env=ENV, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )
        if res.returncode == 0:
            print(f'[A19 OPT] Selected CPU target: -mcpu={cpu}', flush=True)
            return cpu
    return 'apple-a15'


def get_ios_sysroot() -> str:
    path = subprocess.check_output(
        ['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], env=ENV, text=True
    ).strip()
    print(f'[IOS SDK] Using sysroot: {path}', flush=True)
    return path


def prepare_game_files():
    GAME_DIR.mkdir(parents=True, exist_ok=True)
    copied = []
    for d in (ROOT, ROOT / 'game'):
        if not d.is_dir():
            continue
        for p in d.iterdir():
            if p.is_file() and p.suffix.lower() in ('.xex', '.dll', '.sdb'):
                shutil.copy2(p, GAME_DIR / p.name)
                copied.append(p.name)
    if not (GAME_DIR / 'default.xex').is_file():
        raise RuntimeError('Не найден default.xex в корне репозитория!')
    print(f'[GAME] Prepared files: {sorted(set(copied))}', flush=True)


def find_dynamic_moltenvk_ios():
    """Находит именно ДИНАМИЧЕСКИЙ MoltenVK.framework под ios-arm64 (не static и не simulator)."""
    for fw in MOLTENVK_DIR.rglob('MoltenVK.framework'):
        posix = fw.as_posix().lower()
        if 'ios-arm64' not in posix or 'simulator' in posix or 'static' in posix:
            continue
        binary = fw / 'MoltenVK'
        if not binary.is_file():
            continue
        info = subprocess.check_output(['file', str(binary)], text=True)
        if 'dynamically linked shared library' in info:
            return fw
    return None


def resolve_moltenvk_download_url():
    """Берёт URL через GitHub API с токеном, либо напрямую через latest/download без API."""
    headers = {'User-Agent': 'naruto-ios-builder', 'Accept': 'application/vnd.github+json'}
    token = os.environ.get('GITHUB_TOKEN') or os.environ.get('GH_TOKEN')
    if token:
        headers['Authorization'] = f'Bearer {token}'
    try:
        req = urllib.request.Request(
            'https://api.github.com/repos/KhronosGroup/MoltenVK/releases/latest',
            headers=headers
        )
        with urllib.request.urlopen(req, timeout=30) as resp:
            release = json.loads(resp.read().decode())
        assets = release.get('assets', [])
        for preferred in ('MoltenVK-ios.tar', 'MoltenVK-all.tar'):
            asset = next((a for a in assets if a['name'] == preferred), None)
            if asset:
                return asset['name'], asset['browser_download_url']
    except Exception as exc:
        print(f'[MoltenVK][WARN] GitHub API fallback ({exc}), using direct download URL', flush=True)

    return 'MoltenVK-ios.tar', 'https://github.com/KhronosGroup/MoltenVK/releases/latest/download/MoltenVK-ios.tar'


def fetch_moltenvk_ios():
    existing = find_dynamic_moltenvk_ios()
    if existing:
        print(f'[MoltenVK] Cached dynamic framework: {existing}', flush=True)
        return existing

    name, url = resolve_moltenvk_download_url()
    MOLTENVK_DIR.mkdir(parents=True, exist_ok=True)
    tar_path = MOLTENVK_DIR / name
    print(f'[MoltenVK] Downloading {url}', flush=True)
    res = subprocess.run(['curl', '-fL', url, '-o', str(tar_path)], env=ENV)
    if res.returncode != 0 and name != 'MoltenVK-all.tar':
        fallback_url = 'https://github.com/KhronosGroup/MoltenVK/releases/latest/download/MoltenVK-all.tar'
        tar_path = MOLTENVK_DIR / 'MoltenVK-all.tar'
        print(f'[MoltenVK] Trying fallback {fallback_url}', flush=True)
        run('curl', '-fL', fallback_url, '-o', tar_path)

    with tarfile.open(tar_path) as tf:
        tf.extractall(MOLTENVK_DIR)
    tar_path.unlink(missing_ok=True)

    fw = find_dynamic_moltenvk_ios()
    if not fw:
        raise RuntimeError('Динамический ios-arm64 MoltenVK.framework не найден после распаковки!')
    print(f'[MoltenVK] Ready dynamic framework: {fw}', flush=True)
    return fw


def checkout(path, url, commit=None):
    if not (path / '.git').exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        run('git', 'clone', '--depth', '1', url, path)
    if commit:
        current = subprocess.check_output(['git', '-C', str(path), 'rev-parse', 'HEAD'], text=True).strip()
        if current != commit:
            run('git', '-C', path, 'fetch', '--depth', '1', 'origin', commit)
            run('git', '-C', path, 'checkout', '--detach', commit)


def apply_patches(repo, patches):
    record = BUILD / 'applied-patches' / repo.relative_to(BUILD).as_posix().replace('/', '_')
    applied = sorted(record.glob('*.patch')) if record.is_dir() else []
    wanted = [p.read_bytes() for p in patches]
    if [p.read_bytes() for p in applied] == wanted:
        return
    for p in reversed(applied):
        run('git', '-C', repo, 'apply', '--reverse', p)
    if record.is_dir():
        shutil.rmtree(record)
    record.mkdir(parents=True)
    for i, p in enumerate(patches):
        run('git', '-C', repo, 'apply', p)
        shutil.copy2(p, record / f'{i:02d}-{p.name}')


def run_audit():
    """Выгрузка контракта gpu::Engine, фабрики бэкендов, CMake и шейдер-пайплайна для нативного Metal."""
    AUDIT_OUT.parent.mkdir(parents=True, exist_ok=True)
    out = []

    def dump_file(label, path: Path, max_lines=None):
        out.append(f'\n===== FILE: {label} ({path}) =====')
        if not path.is_file():
            out.append('<MISSING>')
            return
        lines = path.read_text(errors='replace').splitlines()
        limit = len(lines) if max_lines is None else min(len(lines), max_lines)
        for idx in range(limit):
            out.append(f'{idx + 1:4d}: {lines[idx]}')
        if max_lines is not None and len(lines) > max_lines:
            out.append(f'... <truncated {len(lines) - max_lines} lines>')

    # 1. Дерево файлов app/src/gpu, tools/native-renderer и sdk codegen (для v17)
    for rel_dir in ('app/src/gpu', 'tools/native-renderer', 'sdk/include/rex/codegen', 'sdk/src/codegen'):
        base = PC / rel_dir
        out.append(f'\n===== TREE: {rel_dir} =====')
        if base.is_dir():
            for p in sorted(base.rglob('*')):
                if p.is_file():
                    out.append(p.relative_to(PC).as_posix())
        else:
            out.append('<MISSING>')

    # 2. Весь базовый интерфейс бэкенда (не vulkan/d3d12)
    backend_dir = PC / 'app/src/gpu/backend'
    if backend_dir.is_dir():
        for p in sorted(backend_dir.iterdir()):
            if p.is_file() and p.suffix in ('.h', '.hpp', '.cpp', '.cc'):
                dump_file(f'BACKEND {p.name}', p)

    # 3. Шейдерный пакет, настройки, форматы, UI, CMake и скрипты шейдер-кэша
    for rel in (
        'app/CMakeLists.txt',
        'app/src/gpu/settings.h',
        'app/src/gpu/settings.cpp',
        'app/src/gpu/shaders/package.h',
        'app/src/gpu/shaders/package.cpp',
        'app/src/gpu/shaders/pipelines.h',
        'app/src/gpu/common/platform.h',
        'app/src/gpu/common/platform_posix.cpp',
        'app/src/gpu/d3d/present.cpp',
        'app/src/gpu/backend/vulkan/formats.h',
        'app/src/gpu/backend/vulkan/completion.h',
        'app/src/gpu/backend/vulkan/ui.inc',
        'tools/native-renderer/shader-cache.cmake',
        'tools/native-renderer/build-shader-cache.py',
    ):
        dump_file(f'PC {rel}', PC / rel)

    # 4. Расширенный аудит для v17: app/src/gpu/d3d/*, sdk codegen ppc_context/barriers
    d3d_dir = PC / 'app/src/gpu/d3d'
    if d3d_dir.is_dir():
        for p in sorted(d3d_dir.rglob('*')):
            if p.is_file() and p.suffix in ('.h', '.hpp', '.cpp', '.cc'):
                dump_file(f'D3D {p.relative_to(d3d_dir).as_posix()}', p, max_lines=350)
    for rel in (
        'sdk/include/rex/runtime/guest/context.h',
        'sdk/include/rex/codegen/ppc_context.h',
        'sdk/include/rex/ppc/context.h',
        'sdk/src/runtime/guest/memory.cpp',
    ):
        if (PC / rel).is_file():
            dump_file(f'SDK {rel}', PC / rel, max_lines=300)
    for p in sorted((SDK / 'include').rglob('*context*.h')) if (SDK / 'include').is_dir() else []:
        dump_file(f'SDK_CTX {p.relative_to(SDK).as_posix()}', p, max_lines=260)
    for p in sorted((SDK / 'include').rglob('*ppc*.h')) if (SDK / 'include').is_dir() else []:
        if 'context' not in p.name:
            dump_file(f'SDK_PPC {p.relative_to(SDK).as_posix()}', p, max_lines=220)

    AUDIT_OUT.write_text('\n'.join(out) + '\n', encoding='utf-8')
    print(f'[AUDIT] Written {AUDIT_OUT} ({AUDIT_OUT.stat().st_size / 1024:.1f} KB)', flush=True)


def build_host_shader_tools(gen, ccache_flags, jobs):
    """Собирает shader_compress и smolv_encode как хостовые macOS-утилиты для шага шейдер-кэша."""
    src_dir = BUILD / 'host-shader-tools-src'
    build_dir = BUILD / 'host-shader-tools'
    compress_bin = build_dir / 'shader_compress'
    smolv_bin = build_dir / 'smolv_encode'
    if compress_bin.is_file() and smolv_bin.is_file():
        print(f'[CACHE] Reusing host shader tools: {build_dir}', flush=True)
        return compress_bin, smolv_bin

    tools = (PC / 'tools/native-renderer').as_posix()
    thirdparty = (PC / 'tools/xenosrecomp/thirdparty').as_posix()
    src_dir.mkdir(parents=True, exist_ok=True)
    (src_dir / 'CMakeLists.txt').write_text(
        'cmake_minimum_required(VERSION 3.25)\n'
        'project(HostShaderTools LANGUAGES C CXX)\n'
        'set(CMAKE_CXX_STANDARD 23)\n'
        'set(ZSTD_BUILD_SHARED OFF CACHE BOOL "" FORCE)\n'
        'set(ZSTD_BUILD_STATIC ON CACHE BOOL "" FORCE)\n'
        'set(ZSTD_BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)\n'
        'set(ZSTD_BUILD_TESTS OFF CACHE BOOL "" FORCE)\n'
        'set(ZSTD_BUILD_CONTRIB OFF CACHE BOOL "" FORCE)\n'
        'set(ZSTD_BUILD_DICTBUILDER OFF CACHE BOOL "" FORCE)\n'
        'set(ZSTD_MULTITHREAD_SUPPORT OFF CACHE BOOL "" FORCE)\n'
        'set(ZSTD_LEGACY_SUPPORT OFF CACHE BOOL "" FORCE)\n'
        f'add_subdirectory("{thirdparty}/zstd/build/cmake" zstd)\n'
        f'add_executable(shader_compress "{tools}/shader-compress.cpp")\n'
        'target_link_libraries(shader_compress PRIVATE libzstd_static)\n'
        f'add_executable(smolv_encode "{tools}/smolv-encode.cpp" "{thirdparty}/smol-v/source/smolv.cpp")\n'
        f'target_include_directories(smolv_encode PRIVATE "{thirdparty}/smol-v/source")\n'
    )
    run('cmake', *gen, '-S', src_dir, '-B', build_dir, '-DCMAKE_BUILD_TYPE=Release',
        '-DCMAKE_OSX_ARCHITECTURES=arm64', *ccache_flags)
    run('cmake', '--build', build_dir, '--parallel', jobs)
    return compress_bin, smolv_bin


def build_manifest():
    app = PC / 'app'
    quote = lambda p: json.dumps(str(p))
    value = lambda line: json.loads(line.split('=', 1)[1])
    sections = [[]]
    for line in (app / 'narutorise_manifest.toml').read_text().splitlines():
        if line.startswith('['):
            sections.append([])
        sections[-1].append(line)
    lines = []
    for section in sections:
        files = [value(l) for l in section if l.split('=', 1)[0].strip() == 'file_path']
        if section and section[0].strip() == '[[modules]]' and not (GAME_DIR / Path(files[0]).name).is_file():
            continue
        for line in section:
            key = line.split('=', 1)[0].strip()
            if key == 'game_root':
                line = 'game_root = ' + quote(GAME_DIR)
            elif key == 'file_path':
                line = 'file_path = ' + quote(GAME_DIR / Path(value(line)).name)
            lines.append(line)
    content = '\n'.join(lines) + '\n'
    (app / 'narutorise_manifest.toml').write_text(content)
    target = app / 'narutorise_manifest.ios.toml'
    target.write_text(content)
    return target


def strip_binary(path):
    subprocess.run(['strip', '-x', str(path)], env=ENV, check=False)


def prepare_launch_screen(app_dir: Path) -> dict:
    """Готовит темный LaunchScreen с артами/иконкой, если в корне репо есть AppIcon.png или icon.*."""
    candidates = [
        ROOT / f'{stem}.{ext}'
        for stem in ('AppIcon', 'appicon', 'icon', 'Icon')
        for ext in ('png', 'jpg', 'jpeg')
    ]
    src = next((p for p in candidates if p.is_file()), None)
    if not src:
        return {}
    launch_img = app_dir / 'LaunchImage.png'
    subprocess.run(
        ['sips', '-s', 'format', 'png', '-z', '512', '512', str(src), '--out', str(launch_img)],
        env=ENV, check=True, stdout=subprocess.DEVNULL
    )
    print('[LAUNCH] Prepared LaunchImage.png for UILaunchScreen', flush=True)
    return {
        'UIImageName': 'LaunchImage',
        'UIImageRespectsSafeAreaInsets': True,
    }


def build_ios_icons(app_dir: Path):
    """Если в корне репо лежит AppIcon.png (или icon.png/jpg) — нарезает полный набор iOS AppIcon через sips."""
    candidates = [
        ROOT / f'{stem}.{ext}'
        for stem in ('AppIcon', 'appicon', 'icon', 'Icon')
        for ext in ('png', 'jpg', 'jpeg')
    ]
    src = next((p for p in candidates if p.is_file()), None)
    if not src:
        print('[ICON][SKIP] AppIcon.png / icon.png not found in repo root', flush=True)
        return []

    icon_specs = (
        ('AppIcon60x60@2x.png', 120),
        ('AppIcon60x60@3x.png', 180),
        ('AppIcon76x76@2x.png', 152),
        ('AppIcon83.5x83.5@2x.png', 167),
        ('AppIcon1024x1024.png', 1024),
    )
    generated = []
    for name, px in icon_specs:
        out = app_dir / name
        subprocess.run(
            ['sips', '-s', 'format', 'png', '-z', str(px), str(px), str(src), '--out', str(out)],
            env=ENV, check=True, stdout=subprocess.DEVNULL
        )
        generated.append(name)
    print(f'[ICON][OK] Generated {len(generated)} iOS icons from {src.name}', flush=True)
    return generated


def find_built_executable(binaries: Path) -> Path:
    candidates = [
        binaries / 'narutorise.app/narutorise',
        binaries / 'Release-iphoneos/narutorise.app/narutorise',
        binaries / 'narutorise',
        binaries / 'Release-iphoneos/narutorise',
    ]
    for p in candidates:
        if p.is_file():
            return p
    for p in binaries.rglob('narutorise'):
        if p.is_file() and 'CMakeFiles' not in p.parts:
            return p
    raise RuntimeError('Бинарник narutorise не найден после сборки!')


def fix_macho_deps(binary: Path, bundled_dylibs: set[str], is_dylib: bool = False):
    """Переписывает абсолютные пути раннера в Mach-O бинарниках и dylib на @rpath/... для запуска на iPhone."""
    if is_dylib:
        subprocess.run(['install_name_tool', '-id', f'@rpath/{binary.name}', str(binary)], env=ENV, check=False)
    existing_rpaths: set[str] = set()
    try:
        lc_out = subprocess.check_output(['otool', '-l', str(binary)], env=ENV, text=True)
        for m_rp in re.finditer(r'cmd LC_RPATH\s+cmdsize \d+\s+path (\S+)', lc_out):
            existing_rpaths.add(m_rp.group(1))
    except Exception:
        pass
    for rpath in ('@executable_path/Frameworks', '@executable_path/Frameworks/MoltenVK.framework', '@loader_path'):
        if rpath not in existing_rpaths:
            subprocess.run(['install_name_tool', '-add_rpath', rpath, str(binary)], env=ENV, check=False)
    out = subprocess.check_output(['otool', '-L', str(binary)], env=ENV, text=True)
    for line in out.splitlines()[1:]:
        dep = line.strip().split(' (', 1)[0]
        if not dep or dep.startswith(('/usr/lib/', '/System/Library/')):
            continue
        dep_name = Path(dep).name
        if is_dylib and dep_name == binary.name:
            continue
        if dep_name in bundled_dylibs and dep != f'@rpath/{dep_name}':
            subprocess.run(['install_name_tool', '-change', dep, f'@rpath/{dep_name}', str(binary)], env=ENV, check=False)
        elif 'moltenvk' in dep_name.lower() and dep != '@rpath/MoltenVK.framework/MoltenVK':
            subprocess.run(
                ['install_name_tool', '-change', dep, '@rpath/MoltenVK.framework/MoltenVK', str(binary)],
                env=ENV, check=False
            )



def prepare_pgo_profile(mode: str) -> tuple[str, Path | None, str]:
    """Prepares LLVM PGO state: returns (active_mode, profdata_path, cache_tag)."""
    if mode == 'off':
        return 'off', None, 'off'
    if mode == 'generate':
        print('[PGO] Mode: GENERATE (instrumented IPA -> writes Documents/user/pgo/naruto_*.profraw)', flush=True)
        return 'generate', None, 'gen'

    pgo_dir = ROOT / 'pgo'
    raw_files: list[Path] = []
    for search_dir in (pgo_dir, ROOT):
        if not search_dir.is_dir():
            continue
        for p in sorted(search_dir.iterdir()):
            if not p.is_file():
                continue
            low = p.name.lower()
            if search_dir == ROOT and not low.startswith('naruto'):
                continue
            if low.endswith(('.profdata', '.profraw', '.profraw.gz')):
                raw_files.append(p)
        if raw_files:
            break

    if not raw_files:
        if mode == 'use':
            raise RuntimeError('PGO mode=use requested, but no .profdata/.profraw(.gz) files found in pgo/!')
        print('[PGO] Mode: auto -> no profiles in pgo/, building standard Full LTO', flush=True)
        return 'off', None, 'off'

    work = BUILD / 'pgo-work'
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True, exist_ok=True)
    merge_inputs: list[Path] = []
    for idx, src in enumerate(raw_files):
        if src.name.lower().endswith('.gz'):
            dst = work / f'in_{idx}_{src.stem}'
            with gzip.open(src, 'rb') as fin, dst.open('wb') as fout:
                shutil.copyfileobj(fin, fout)
            merge_inputs.append(dst)
        else:
            merge_inputs.append(src)

    merged_tmp = (BUILD / 'naruto_tmp.profdata').resolve()
    if len(merge_inputs) == 1 and merge_inputs[0].suffix.lower() == '.profdata':
        shutil.copy2(merge_inputs[0], merged_tmp)
    else:
        run('xcrun', 'llvm-profdata', 'merge', '-sparse', '-o', merged_tmp, *merge_inputs)

    sig = hashlib.sha256(merged_tmp.read_bytes()).hexdigest()[:12]
    merged = (BUILD / f'naruto_{sig}.profdata').resolve()
    shutil.move(str(merged_tmp), str(merged))
    print(f'[PGO] Mode: USE ({len(merge_inputs)} input(s) -> {merged.name}, {merged.stat().st_size / 1024:.1f} KB, sig={sig})', flush=True)
    return 'use', merged, f'use_{sig}'


def build_metal_shader_library(jobs: int, spirv_opt: Path | None = None) -> Path | None:
    """Compiles all SPIR-V game shaders + metal_passes.metal offline into NarutoShaders.metallib.
    Always invokes build_metal_shaders.py so metal_passes.metal changes fast-relink in ~0.2s
    against cached game_shaders.metalar and NEVER ship a stale metallib."""
    script = ROOT / 'build_metal_shaders.py'
    passes = ROOT / 'metal_passes.metal'
    if not script.is_file() or not passes.is_file():
        print('[METAL][SKIP] build_metal_shaders.py or metal_passes.metal missing', flush=True)
        return None
    spv_dir = BUILD / 'app-ios/shader_cache/work/spirv/spirv'
    out_lib = BUILD / 'app-ios/NarutoShaders.metallib'
    store_dir = BUILD / 'shader-store'
    store_dir.mkdir(parents=True, exist_ok=True)
    extra_args = []
    if spirv_opt and spirv_opt.is_file():
        extra_args.extend(['--spirv-opt', spirv_opt])
        if ENV.get('NARUTO_ENABLE_SPIRV_OPT', '').strip() == '1':
            extra_args.append('--enable-spirv-opt')
    overrides_dir = ROOT / 'shader_overrides'
    if overrides_dir.is_dir():
        extra_args.extend(['--overrides-dir', overrides_dir])
    fast_ps = ENV.get('NARUTO_FAST_MATH_PS', 'safe').strip() or 'safe'
    fp16_ps = ENV.get('NARUTO_FP16_PS', 'medium').strip() or 'medium'
    extra_args.extend(['--fast-math-ps', fast_ps, '--fp16-ps', fp16_ps])
    run(
        'python3', script,
        '--spv-dir', spv_dir,
        '--passes-metal', passes,
        '--out', out_lib,
        '--work', BUILD / 'metal-shaders-work',
        '--store', store_dir,
        *extra_args,
        '--jobs', str(jobs),
    )
    return out_lib


def package_ipa(moltenvk_fw, metal_lib: Path | None = None, keep_pgo_symbols: bool = False):
    binaries = BUILD / 'app-ios'
    sdk_ios_install = BUILD / 'sdk-ios-install'
    payload = BUILD / 'Payload'
    app_dir = payload / 'NarutoRise.app'
    frameworks = app_dir / 'Frameworks'
    shutil.rmtree(payload, ignore_errors=True)
    frameworks.mkdir(parents=True, exist_ok=True)

    exe = find_built_executable(binaries)
    print(f'[IPA] Using executable: {exe}', flush=True)
    target_exe = app_dir / 'narutorise'
    shutil.copy2(exe, target_exe)
    if not keep_pgo_symbols:
        strip_binary(target_exe)

    # Копируем MoltenVK.framework (fallback при NARUTO_IOS_BACKEND=vulkan)
    shutil.copytree(moltenvk_fw, frameworks / 'MoltenVK.framework', dirs_exist_ok=True)
    if metal_lib and metal_lib.is_file():
        shutil.copy2(metal_lib, app_dir / 'NarutoShaders.metallib')
        print(f'[IPA] Bundled Native Metal shader library: NarutoShaders.metallib ({metal_lib.stat().st_size / 1024:.1f} KB)', flush=True)

    # Собираем ВСЕ .dylib из app-ios, sdk-ios-install и sdk/out/ios-arm64 (librexruntime, librexgpu-xenos, модули игры)
    bundled_dylibs: set[str] = set()
    search_roots = [binaries, sdk_ios_install, SDK / 'out/ios-arm64']
    for root_dir in search_roots:
        if not root_dir.is_dir():
            continue
        for lib in root_dir.rglob('*.dylib'):
            if lib.is_symlink() or not lib.is_file():
                continue
            if 'moltenvk' in lib.name.lower() or 'CMakeFiles' in lib.parts:
                continue
            if lib.name in bundled_dylibs:
                continue
            dst = frameworks / lib.name
            shutil.copy2(lib, dst)
            if not keep_pgo_symbols:
                strip_binary(dst)
            bundled_dylibs.add(lib.name)
            print(f'[IPA] Bundled dylib: {lib.name}', flush=True)

    # Переписываем rpath и зависимости на @rpath/...
    for dylib_name in sorted(bundled_dylibs):
        fix_macho_deps(frameworks / dylib_name, bundled_dylibs, is_dylib=True)
    fix_macho_deps(target_exe, bundled_dylibs, is_dylib=False)

    print('[IPA] Final otool -L narutorise:', flush=True)
    print(subprocess.check_output(['otool', '-L', str(target_exe)], env=ENV, text=True), flush=True)
    for dylib_name in sorted(bundled_dylibs):
        if dylib_name.startswith('libnarutorise_'):
            shutil.copy2(frameworks / dylib_name, app_dir / dylib_name)
            print(f'[IPA] Mirrored game module dylib next to executable: {dylib_name}', flush=True)
            print(f'[IPA] Final otool -L {dylib_name}:', flush=True)
            print(subprocess.check_output(['otool', '-L', str(frameworks / dylib_name)], env=ENV, text=True), flush=True)
            nm_out = subprocess.run(['nm', '-gU', str(frameworks / dylib_name)], env=ENV, capture_output=True, text=True)
            rex_syms = [l for l in nm_out.stdout.splitlines() if 'ReXModule_' in l]
            print(f'[IPA] Exported ReXModule symbols in {dylib_name}: {rex_syms}', flush=True)

    # Копируем ресурсы, которые CMake сложил рядом с бинарником (в narutorise.app/ или build/app-ios/)
    skip_names = {'narutorise', 'Info.plist', 'Frameworks', '_CodeSignature', 'PkgInfo'}
    if exe.parent.name.endswith('.app'):
        for item in exe.parent.iterdir():
            if item.name in skip_names:
                continue
            dst = app_dir / item.name
            if item.is_dir():
                shutil.copytree(item, dst, dirs_exist_ok=True)
            elif item.is_file() and item.suffix != '.dylib':
                shutil.copy2(item, dst)

    if (binaries / 'defaults').is_dir():
        shutil.copytree(binaries / 'defaults', app_dir / 'defaults', dirs_exist_ok=True)

    defaults_toml = app_dir / 'defaults/narutorise.toml'
    defaults_toml.parent.mkdir(parents=True, exist_ok=True)
    macos_cfg_path = MACOS_PORT / 'macos/narutorise.toml'
    base_cfg_path = PC / 'app/narutorise.toml'
    if macos_cfg_path.is_file():
        shutil.copy2(macos_cfg_path, defaults_toml)
    elif base_cfg_path.is_file():
        shutil.copy2(base_cfg_path, defaults_toml)

    icon_files = build_ios_icons(app_dir)
    launch_cfg = prepare_launch_screen(app_dir)

    info = {
        'CFBundleIdentifier': 'local.narutorise.ios',
        'CFBundleName': 'Naruto Rise of a Ninja',
        'CFBundleDisplayName': 'Naruto Rise',
        'CFBundleExecutable': 'narutorise',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': '0.4.0',
        'CFBundleVersion': '1',
        'LSRequiresIPhoneOS': True,
        'MinimumOSVersion': '18.0',
        'UILaunchScreen': launch_cfg or {},
        'UIRequiredDeviceCapabilities': ['arm64', 'metal'],
        'UIFileSharingEnabled': True,
        'LSSupportsOpeningDocumentsInPlace': True,
        'LSApplicationCategoryType': 'public.app-category.games',
        'LSSupportsGameMode': True,
        'CADisableMinimumFrameDurationOnPhone': False,
        'UIApplicationSupportsIndirectInputEvents': True,
        'GCSupportsControllerUserInteraction': True,
        'GCSupportedGameControllers': [{'ProfileName': 'ExtendedGamepad'}],
        'UIRequiresFullScreen': True,
        'UIStatusBarHidden': True,
        'UIViewControllerBasedStatusBarAppearance': False,
        'UISupportedInterfaceOrientations': [
            'UIInterfaceOrientationLandscapeLeft',
            'UIInterfaceOrientationLandscapeRight',
        ],
    }
    if icon_files:
        info['CFBundleIcons'] = {
            'CFBundlePrimaryIcon': {
                'CFBundleIconFiles': ['AppIcon60x60'],
                'UIPrerenderedIcon': True,
            },
        }
        info['CFBundleIcons~ipad'] = {
            'CFBundlePrimaryIcon': {
                'CFBundleIconFiles': ['AppIcon60x60', 'AppIcon76x76', 'AppIcon83.5x83.5'],
                'UIPrerenderedIcon': True,
            },
        }
        info['CFBundleIconFiles'] = icon_files

    with (app_dir / 'Info.plist').open('wb') as f:
        plistlib.dump(info, f)

    IPA.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(IPA, 'w', zipfile.ZIP_DEFLATED) as zf:
        for file in payload.rglob('*'):
            if file.is_file():
                zf.write(file, file.relative_to(BUILD))
    print(f'[SUCCESS] IPA ready: {IPA} ({IPA.stat().st_size / 1024 / 1024:.1f} MB)', flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--jobs', type=int, default=os.cpu_count() or 4)
    parser.add_argument('--audit-only', action='store_true')
    parser.add_argument('--fast-dev', action='store_true',
                        help='Отключает -flto=thin для ускорения линковки при отладке')
    parser.add_argument('--full-lto', action='store_true',
                        help='Явно включает -flto=full (уже включено по умолчанию в v12.14)')
    parser.add_argument('--thin-lto', action='store_true',
                        help='Переключает обратно на -flto=thin для более быстрой линковки')
    parser.add_argument('--pgo-mode', choices=('auto', 'generate', 'use', 'off'), default='auto',
                        help='LLVM PGO: auto (использует pgo/*.profraw/.profdata если есть), generate, use, off')
    args = parser.parse_args()

    checkout(MACOS_PORT, 'https://github.com/QRMods/naruto-rise-macos.git')
    sources = json.loads((MACOS_PORT / 'sources.json').read_text())
    checkout(PC, sources['pc']['url'], sources['pc']['commit'])
    checkout(PS5, sources['ps5']['url'], sources['ps5']['commit'])
    checkout(SDK, sources['sdk']['url'], sources['sdk']['commit'])
    checkout(PLUME, sources['plume']['url'], sources['plume']['commit'])

    apply_patches(PC, sorted((MACOS_PORT / 'macos/patches/pc').glob('*.patch')))
    apply_patches(SDK, [*sorted((PC / 'patches/sdk').glob('*.patch')),
                        *sorted((MACOS_PORT / 'macos/patches/sdk').glob('*.patch'))])

    if args.audit_only:
        run_audit()
        return

    prepare_game_files()
    best_cpu = detect_best_apple_cpu()
    ios_sysroot = get_ios_sysroot()
    moltenvk_fw = fetch_moltenvk_ios()

    run('git', '-C', SDK, 'submodule', 'update', '--init', '--depth', '1', '--jobs', args.jobs)
    run('git', '-C', PC, 'submodule', 'update', '--init', '--depth', '1', '--jobs', args.jobs,
        *(f'tools/xenosrecomp/thirdparty/{n}' for n in ('dxc-bin', 'fmt', 'smol-v', 'xxHash', 'zstd')),
        'third_party/rmlui', 'third_party/freetype')
    run('git', '-C', PLUME, 'submodule', 'update', '--init', '--depth', '1', '--jobs', args.jobs,
        'contrib/volk', 'contrib/Vulkan-Headers', 'contrib/VulkanMemoryAllocator')

    has_ninja = bool(shutil.which('ninja'))
    gen = ['-G', 'Ninja'] if has_ninja else []
    ninja_keep = ['--', '-k', '0'] if has_ninja else []

    ccache_flags = []
    if shutil.which('ccache'):
        ccache_flags = [
            '-DCMAKE_C_COMPILER_LAUNCHER=ccache',
            '-DCMAKE_CXX_COMPILER_LAUNCHER=ccache',
            '-DCMAKE_OBJC_COMPILER_LAUNCHER=ccache',
            '-DCMAKE_OBJCXX_COMPILER_LAUNCHER=ccache',
        ]
        print('[CACHE] ccache enabled', flush=True)

    # 1. HOST (macOS ARM64 — ДО iOS-патчей, на чистом upstream SDK)
    rexglue_bin = BUILD / 'sdk-host-install/bin/rexglue'
    if not rexglue_bin.is_file():
        run('cmake', *gen, '-S', SDK, '-B', BUILD / 'sdk-host', '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_ARCHITECTURES=arm64', *ccache_flags,
            f'-DCMAKE_INSTALL_PREFIX={BUILD / "sdk-host-install"}',
            f'-DCPM_SOURCE_CACHE={BUILD / "dependencies"}', '-DREXGLUE_ENABLE_TRACY=OFF',
            '-DREXGLUE_ENABLE_FIDELITYFX=OFF', '-DREXGLUE_ENABLE_PERF_COUNTERS=OFF')
        run('cmake', '--build', BUILD / 'sdk-host', '--target', 'install', '--parallel', args.jobs)
    else:
        print(f'[CACHE] Reusing host rexglue: {rexglue_bin}', flush=True)

    manifest_path = build_manifest()
    cg_stamp = PC / 'app/generated/default/codegen.build.stamp'
    cg_hash_file = BUILD / 'codegen.sha256'
    h_cg = hashlib.sha256()
    h_cg.update(manifest_path.read_bytes())
    for gf in sorted(GAME_DIR.iterdir()):
        if gf.is_file():
            st = gf.stat()
            h_cg.update(f'{gf.name}:{st.st_size}:{int(st.st_mtime)}'.encode())
    cg_sig = h_cg.hexdigest()
    if cg_stamp.is_file() and cg_hash_file.is_file() and cg_hash_file.read_text().strip() == cg_sig:
        print('[CACHE] Reusing generated guest code (manifest & game files unchanged)', flush=True)
    else:
        run(rexglue_bin, 'codegen', manifest_path, cwd=PC / 'app')
        cg_stamp.touch()
        cg_hash_file.write_text(cg_sig)

    validator = BUILD / 'spirv-tools/tools/spirv-val'
    optimizer = BUILD / 'spirv-tools/tools/spirv-opt'
    if not validator.is_file() or not optimizer.is_file():
        spirv = SDK / 'thirdparty'
        run('cmake', *gen, '-S', spirv / 'spirv-tools', '-B', BUILD / 'spirv-tools', '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_ARCHITECTURES=arm64', *ccache_flags,
            f'-DSPIRV-Headers_SOURCE_DIR={spirv / "spirv-headers"}',
            '-DSPIRV_SKIP_TESTS=ON', '-DSPIRV_WERROR=OFF')
        run('cmake', '--build', BUILD / 'spirv-tools', '--target', 'spirv-val', 'spirv-opt', '--parallel', args.jobs)
    else:
        print(f'[CACHE] Reusing host spirv-val & spirv-opt: {validator.parent}', flush=True)

    host_compress, host_smolv = build_host_shader_tools(gen, ccache_flags, args.jobs)

    # 2. Применяем iOS-патчи только после сборки хостовых инструментов
    patch_info = apply_ios_patches(ROOT, PC, SDK, PLUME) or {}
    perf_off = bool(patch_info.get('perf_counters_stubbed', False))

    # 3. TARGET (iOS ARM64 / A19)
    env_thin = ENV.get('NARUTORISE_THIN_LTO', '').strip() in ('1', 'true', 'yes', 'on')
    use_full_lto = (not args.fast_dev) and (not args.thin_lto) and (not env_thin)
    if args.fast_dev:
        print('[BUILD MODE] --fast-dev enabled: -O2 without ThinLTO for fast linking', flush=True)
        opt_c = (
            f'-O2 -mcpu={best_cpu} -fomit-frame-pointer '
            '-ffunction-sections -fdata-sections -DNDEBUG'
        )
        link_flags = '-Wl,-dead_strip'
    elif use_full_lto:
        print(f'[BUILD MODE] --full-lto enabled: -O3 -flto=full -mcpu={best_cpu} -fno-stack-protector', flush=True)
        opt_c = (
            f'-O3 -flto=full -mcpu={best_cpu} -fomit-frame-pointer '
            '-fno-stack-protector '
            '-fno-math-errno -fno-trapping-math -ffp-contract=fast '
            '-ffunction-sections -fdata-sections -DNDEBUG'
        )
        link_flags = f'-flto=full -O3 -mcpu={best_cpu} -Wl,-dead_strip -Wl,-dead_strip_dylibs'
    else:
        opt_c = (
            f'-O3 -flto=thin -mcpu={best_cpu} -fomit-frame-pointer '
            '-fno-stack-protector '
            '-fno-math-errno -fno-trapping-math -ffp-contract=fast '
            '-ffunction-sections -fdata-sections -DNDEBUG'
        )
        link_flags = f'-flto=thin -O3 -mcpu={best_cpu} -Wl,-dead_strip -Wl,-dead_strip_dylibs'
    pgo_state, pgo_profdata, pgo_tag = prepare_pgo_profile(args.pgo_mode)
    if pgo_state == 'generate':
        opt_c += ' -fprofile-instr-generate -DNARUTO_IOS_PGO_GENERATE=1'
        link_flags += ' -fprofile-instr-generate'
    elif pgo_state == 'use' and pgo_profdata:
        opt_c += f' -fprofile-instr-use={pgo_profdata} -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date'
    perf_define = ' -DNARUTO_IOS_PERF_STUB=1' if perf_off else ''
    opt_cxx = f'{opt_c} -fvisibility-inlines-hidden -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_NONE -DSPDLOG_ACTIVE_LEVEL=4{perf_define}'
    print(f'[A19 OPT] REXGLUE_ENABLE_PERF_COUNTERS={"OFF (zero-overhead stub)" if perf_off else "ON (fallback)"}', flush=True)
    sdk_ios_install = BUILD / 'sdk-ios-install'
    ios_flags = [
        '-DCMAKE_SYSTEM_NAME=iOS',
        '-DCMAKE_SYSTEM_PROCESSOR=arm64',
        f'-DCMAKE_OSX_SYSROOT={ios_sysroot}',
        '-DCMAKE_OSX_ARCHITECTURES=arm64',
        '-DCMAKE_OSX_DEPLOYMENT_TARGET=18.0',
        '-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY',
        '-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO',
        *ccache_flags,
        f'-DCMAKE_C_FLAGS_RELEASE={opt_c}',
        f'-DCMAKE_CXX_FLAGS_RELEASE={opt_cxx}',
        f'-DCMAKE_OBJC_FLAGS_RELEASE={opt_c}',
        f'-DCMAKE_OBJCXX_FLAGS_RELEASE={opt_cxx}',
        f'-DCMAKE_EXE_LINKER_FLAGS_RELEASE={link_flags}',
        f'-DCMAKE_SHARED_LINKER_FLAGS_RELEASE={link_flags}',
        f'-DCMAKE_FRAMEWORK_PATH={moltenvk_fw.parent}',
    ]

    # 4. Кросс-компиляция SDK под iOS (пропускаем, если SDK и ios_patcher.py не менялись)
    sdk_stamp = sdk_ios_install / '.sdk_ios.sha256'
    h_sdk = hashlib.sha256()
    h_sdk.update((ROOT / 'ios_patcher.py').read_bytes())
    h_sdk.update(best_cpu.encode())
    h_sdk.update(b'perf_v23_0_max60_msaa1x_sh05_const64_dualkick_fp16split')
    h_sdk.update(pgo_tag.encode())
    h_sdk.update(b'fast_dev' if args.fast_dev else (b'full_lto' if use_full_lto else b'thin_lto'))
    h_sdk.update(b'perf_off' if perf_off else b'perf_on')
    h_sdk.update(ENV.get('DEVELOPER_DIR', '').encode())
    h_sdk.update(sources['sdk']['commit'].encode())
    sdk_sig = h_sdk.hexdigest()
    if (
        (sdk_ios_install / 'lib/librexruntime.dylib').is_file()
        and sdk_stamp.is_file()
        and sdk_stamp.read_text().strip() == sdk_sig
    ):
        print(f'[CACHE] Reusing prebuilt sdk-ios-install (stamp {sdk_sig[:12]})', flush=True)
    else:
        shutil.rmtree(BUILD / 'sdk-ios', ignore_errors=True)
        shutil.rmtree(sdk_ios_install, ignore_errors=True)
        run('cmake', *gen, '-S', SDK, '-B', BUILD / 'sdk-ios', '-DCMAKE_BUILD_TYPE=Release',
            *ios_flags, f'-DCMAKE_INSTALL_PREFIX={sdk_ios_install}',
            f'-DCPM_SOURCE_CACHE={BUILD / "dependencies"}', '-DCMAKE_EXPORT_NO_PACKAGE_REGISTRY=ON',
            '-DREXGLUE_BUILD_TOOLS=OFF', '-DREXGLUE_ENABLE_TRACY=OFF',
            '-DREXGLUE_ENABLE_FIDELITYFX=OFF',
            f'-DREXGLUE_ENABLE_PERF_COUNTERS={"OFF" if perf_off else "ON"}')
        run('cmake', '--build', BUILD / 'sdk-ios', '--target', 'install', '--parallel', args.jobs, *ninja_keep)
        sdk_stamp.write_text(sdk_sig)

    # 5. Кросс-компиляция игры и гостевых модулей под iOS
    run('cmake', *gen, '-S', PC / 'app', '-B', BUILD / 'app-ios', '-DCMAKE_BUILD_TYPE=Release',
        *ios_flags,
        f'-DCMAKE_PREFIX_PATH={sdk_ios_install}',
        f'-DCMAKE_FIND_ROOT_PATH={sdk_ios_install}',
        '-DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH',
        '-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH',
        '-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH',
        f'-DNARUTORISE_HOST_REXGLUE={rexglue_bin}',
        '-DNARUTORISE_NATIVE_RENDERER_BOOTSTRAP=ON', f'-DNATIVE_RENDERER_PLUME_SOURCE={PLUME}',
        f'-DNARUTORISE_GAME_DIR={GAME_DIR}', f'-DNARUTORISE_SHADER_STORE={BUILD / "shader-store"}',
        f'-DNARUTORISE_SPIRV_VAL={validator}',
        f'-DNARUTORISE_HOST_SHADER_COMPRESS={host_compress}',
        f'-DNARUTORISE_HOST_SMOLV_ENCODE={host_smolv}',
        '-DNARUTORISE_ENABLE_SENTRY=OFF')

    modules = sorted(f'narutorise_{f.name}' for f in (PC / 'app/generated').iterdir()
                     if f.name != 'default' and (f / 'sources.cmake').is_file())
    run('cmake', '--build', BUILD / 'app-ios', '--target', 'narutorise', *modules, '--parallel', args.jobs, *ninja_keep)

    metal_lib = build_metal_shader_library(args.jobs, spirv_opt=optimizer)
    package_ipa(moltenvk_fw, metal_lib, keep_pgo_symbols=(pgo_state == 'generate'))


if __name__ == '__main__':
    main()
