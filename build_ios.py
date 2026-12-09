#!/usr/bin/env python3
"""Self-contained max-optimized Apple A19 / iOS (ARM64) builder for Naruto: Rise of a Ninja."""
import argparse
import json
import os
from pathlib import Path
import plistlib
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

ENV = dict(os.environ)
if Path('/Applications/Xcode.app/Contents/Developer').is_dir():
    ENV['DEVELOPER_DIR'] = '/Applications/Xcode.app/Contents/Developer'
ENV['CPM_SOURCE_CACHE'] = str(BUILD / 'dependencies')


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


def fetch_moltenvk_ios():
    existing = find_dynamic_moltenvk_ios()
    if existing:
        print(f'[MoltenVK] Cached dynamic framework: {existing}', flush=True)
        return existing

    MOLTENVK_DIR.mkdir(parents=True, exist_ok=True)
    req = urllib.request.Request(
        'https://api.github.com/repos/KhronosGroup/MoltenVK/releases/latest',
        headers={'User-Agent': 'naruto-ios-builder'}
    )
    with urllib.request.urlopen(req) as resp:
        release = json.loads(resp.read().decode())

    assets = release.get('assets', [])
    asset = next((a for a in assets if a['name'] == 'MoltenVK-ios.tar'), None)
    if not asset:
        asset = next((a for a in assets if a['name'] == 'MoltenVK-all.tar'), None)
    if not asset:
        raise RuntimeError('Не найден MoltenVK-ios.tar / MoltenVK-all.tar в релизах KhronosGroup/MoltenVK')

    tar_path = MOLTENVK_DIR / asset['name']
    print(f'[MoltenVK] Downloading {asset["browser_download_url"]}', flush=True)
    run('curl', '-fL', asset['browser_download_url'], '-o', tar_path)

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
    target = app / 'narutorise_manifest.ios.toml'
    target.write_text('\n'.join(lines) + '\n')
    return target


def strip_binary(path):
    subprocess.run(['strip', '-x', str(path)], env=ENV, check=False)


def build_ios_icons(app_dir: Path):
    """Если в корне репо лежит icon.png или icon.jpg — нарезает iOS AppIcon через sips."""
    src = next((ROOT / f'icon.{ext}' for ext in ('png', 'jpg', 'jpeg') if (ROOT / f'icon.{ext}').is_file()), None)
    if not src:
        return []
    generated = []
    for name, px in (('AppIcon60x60@2x.png', 120), ('AppIcon60x60@3x.png', 180), ('AppIcon76x76@2x.png', 152)):
        out = app_dir / name
        subprocess.run(['sips', '-s', 'format', 'png', '-z', str(px), str(px), str(src), '--out', str(out)],
                       env=ENV, check=True, stdout=subprocess.DEVNULL)
        generated.append(name)
    print(f'[ICON] Generated iOS icons from {src.name}', flush=True)
    return generated


def package_ipa(moltenvk_fw):
    binaries = BUILD / 'app-ios'
    payload = BUILD / 'Payload'
    app_dir = payload / 'NarutoRise.app'
    frameworks = app_dir / 'Frameworks'
    shutil.rmtree(payload, ignore_errors=True)
    frameworks.mkdir(parents=True, exist_ok=True)

    exe = next((p for p in [binaries / 'narutorise', binaries / 'Release-iphoneos/narutorise'] if p.is_file()), None)
    if not exe:
        raise RuntimeError('Бинарник narutorise не найден после сборки!')
    target_exe = app_dir / 'narutorise'
    shutil.copy2(exe, target_exe)
    strip_binary(target_exe)
    for rpath in ('@executable_path/Frameworks', '@executable_path/Frameworks/MoltenVK.framework'):
        subprocess.run(['install_name_tool', '-add_rpath', rpath, str(target_exe)], env=ENV, check=False)

    # Вшиваем нативный динамический MoltenVK.framework (ios-arm64)
    shutil.copytree(moltenvk_fw, frameworks / 'MoltenVK.framework', dirs_exist_ok=True)

    for lib in binaries.rglob('*.dylib'):
        if 'moltenvk' in lib.name.lower():
            continue
        dst = frameworks / lib.name
        shutil.copy2(lib, dst)
        strip_binary(dst)

    if (binaries / 'defaults').is_dir():
        shutil.copytree(binaries / 'defaults', app_dir / 'defaults', dirs_exist_ok=True)

    defaults_toml = app_dir / 'defaults/narutorise.toml'
    defaults_toml.parent.mkdir(parents=True, exist_ok=True)
    base_cfg = (PC / 'app/narutorise.toml').read_text() if (PC / 'app/narutorise.toml').is_file() else ''
    macos_cfg = (MACOS_PORT / 'macos/narutorise.toml').read_text() if (MACOS_PORT / 'macos/narutorise.toml').is_file() else ''
    defaults_toml.write_text(
        base_cfg + '\n' + macos_cfg + '\n# iOS A19 Tuning\nfps_limit = 60\nvsync = true\n'
    )

    icon_files = build_ios_icons(app_dir)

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
        'UIRequiredDeviceCapabilities': ['arm64', 'metal'],
        'UIFileSharingEnabled': True,
        'LSSupportsOpeningDocumentsInPlace': True,
        'LSSupportsGameMode': True,
        'CADisableMinimumFrameDurationOnPhone': True,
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
        info['CFBundleIcons'] = {'CFBundlePrimaryIcon': {'CFBundleIconFiles': icon_files}}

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
    args = parser.parse_args()

    prepare_game_files()
    best_cpu = detect_best_apple_cpu()
    moltenvk_fw = fetch_moltenvk_ios()

    checkout(MACOS_PORT, 'https://github.com/QRMods/naruto-rise-macos.git')
    sources = json.loads((MACOS_PORT / 'sources.json').read_text())
    checkout(PC, sources['pc']['url'], sources['pc']['commit'])
    checkout(PS5, sources['ps5']['url'], sources['ps5']['commit'])
    checkout(SDK, sources['sdk']['url'], sources['sdk']['commit'])
    checkout(PLUME, sources['plume']['url'], sources['plume']['commit'])

    run('git', '-C', SDK, 'submodule', 'update', '--init', '--depth', '1', '--jobs', args.jobs)
    run('git', '-C', PC, 'submodule', 'update', '--init', '--depth', '1', '--jobs', args.jobs,
        *(f'tools/xenosrecomp/thirdparty/{n}' for n in ('dxc-bin', 'fmt', 'smol-v', 'xxHash', 'zstd')),
        'third_party/rmlui', 'third_party/freetype')
    run('git', '-C', PLUME, 'submodule', 'update', '--init', '--depth', '1', '--jobs', args.jobs,
        'contrib/volk', 'contrib/Vulkan-Headers', 'contrib/VulkanMemoryAllocator')

    apply_patches(PC, sorted((MACOS_PORT / 'macos/patches/pc').glob('*.patch')))
    apply_patches(SDK, [*sorted((PC / 'patches/sdk').glob('*.patch')),
                        *sorted((MACOS_PORT / 'macos/patches/sdk').glob('*.patch'))])

    # Накатываем iOS + A19 патчи (все изменения строго под TARGET_OS_IPHONE / if(IOS))
    apply_ios_patches(ROOT, PC, SDK, PLUME)

    gen = ['-G', 'Ninja'] if shutil.which('ninja') else []

    # 1. HOST (macOS ARM64): rexglue codegen + spirv-val (пропускаем, если поднято из кэша)
    rexglue_bin = BUILD / 'sdk-host-install/bin/rexglue'
    if not rexglue_bin.is_file():
        run('cmake', *gen, '-S', SDK, '-B', BUILD / 'sdk-host', '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_ARCHITECTURES=arm64', f'-DCMAKE_INSTALL_PREFIX={BUILD / "sdk-host-install"}',
            f'-DCPM_SOURCE_CACHE={BUILD / "dependencies"}', '-DREXGLUE_ENABLE_TRACY=OFF',
            '-DREXGLUE_ENABLE_FIDELITYFX=OFF', '-DREXGLUE_ENABLE_PERF_COUNTERS=OFF')
        run('cmake', '--build', BUILD / 'sdk-host', '--target', 'install', '--parallel', args.jobs)
    else:
        print(f'[CACHE] Reusing host rexglue: {rexglue_bin}', flush=True)

    run(rexglue_bin, 'codegen', build_manifest(), cwd=PC / 'app')
    (PC / 'app/generated/default/codegen.build.stamp').touch()

    validator = BUILD / 'spirv-tools/tools/spirv-val'
    if not validator.is_file():
        spirv = SDK / 'thirdparty'
        run('cmake', *gen, '-S', spirv / 'spirv-tools', '-B', BUILD / 'spirv-tools', '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_ARCHITECTURES=arm64', f'-DSPIRV-Headers_SOURCE_DIR={spirv / "spirv-headers"}',
            '-DSPIRV_SKIP_TESTS=ON', '-DSPIRV_WERROR=OFF')
        run('cmake', '--build', BUILD / 'spirv-tools', '--target', 'spirv-val', '--parallel', args.jobs)
    else:
        print(f'[CACHE] Reusing host spirv-val: {validator}', flush=True)

    # 2. TARGET (iOS ARM64 / A19)
    opt_c = (
        f'-O3 -flto=thin -mcpu={best_cpu} -fomit-frame-pointer '
        '-fno-math-errno -fno-trapping-math -ffunction-sections -fdata-sections -DNDEBUG'
    )
    opt_cxx = f'{opt_c} -fvisibility-inlines-hidden'
    ios_flags = [
        '-DCMAKE_SYSTEM_NAME=iOS',
        '-DCMAKE_SYSTEM_PROCESSOR=arm64',
        '-DCMAKE_OSX_SYSROOT=iphoneos',
        '-DCMAKE_OSX_ARCHITECTURES=arm64',
        '-DCMAKE_OSX_DEPLOYMENT_TARGET=18.0',
        '-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY',
        '-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO',
        f'-DCMAKE_C_FLAGS_RELEASE={opt_c}',
        f'-DCMAKE_CXX_FLAGS_RELEASE={opt_cxx}',
        '-DCMAKE_EXE_LINKER_FLAGS_RELEASE=-flto=thin -Wl,-dead_strip',
        '-DCMAKE_SHARED_LINKER_FLAGS_RELEASE=-flto=thin -Wl,-dead_strip',
        f'-DCMAKE_FRAMEWORK_PATH={moltenvk_fw.parent}',
    ]

    # 3. Кросс-компиляция SDK под iOS
    run('cmake', *gen, '-S', SDK, '-B', BUILD / 'sdk-ios', '-DCMAKE_BUILD_TYPE=Release',
        *ios_flags, f'-DCMAKE_INSTALL_PREFIX={BUILD / "sdk-ios-install"}',
        f'-DCPM_SOURCE_CACHE={BUILD / "dependencies"}', '-DCMAKE_EXPORT_NO_PACKAGE_REGISTRY=ON',
        '-DREXGLUE_ENABLE_TRACY=OFF', '-DREXGLUE_ENABLE_FIDELITYFX=OFF',
        '-DREXGLUE_ENABLE_PERF_COUNTERS=OFF')
    run('cmake', '--build', BUILD / 'sdk-ios', '--target', 'install', '--parallel', args.jobs)

    # 4. Кросс-компиляция игры и гостевых модулей под iOS
    run('cmake', *gen, '-S', PC / 'app', '-B', BUILD / 'app-ios', '-DCMAKE_BUILD_TYPE=Release',
        *ios_flags, f'-DCMAKE_PREFIX_PATH={BUILD / "sdk-ios-install"}',
        '-DNARUTORISE_NATIVE_RENDERER_BOOTSTRAP=ON', f'-DNATIVE_RENDERER_PLUME_SOURCE={PLUME}',
        f'-DNARUTORISE_GAME_DIR={GAME_DIR}', f'-DNARUTORISE_SHADER_STORE={BUILD / "shader-store"}',
        f'-DNARUTORISE_SPIRV_VAL={validator}', '-DNARUTORISE_ENABLE_SENTRY=OFF')

    modules = sorted(f'narutorise_{f.name}' for f in (PC / 'app/generated').iterdir()
                     if f.name != 'default' and (f / 'sources.cmake').is_file())
    run('cmake', '--build', BUILD / 'app-ios', '--target', 'narutorise', *modules, '--parallel', args.jobs)

    package_ipa(moltenvk_fw)


if __name__ == '__main__':
    main()
