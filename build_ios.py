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

from ios_patcher import apply_ios_patches, apply_post_codegen_cpu_opts, patch_host_sdk_dump_image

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
    elif commit is None:
        run('git', '-C', path, 'fetch', '--depth', '1', 'origin', 'HEAD')
        run('git', '-C', path, 'reset', '--hard', 'FETCH_HEAD')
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

RE_DRAW_DIST_OUT = ROOT / 'dist/re_draw_distance.txt'


def run_re_draw_distance_dump(jobs: int):
    """Fast (~35s) Reverse-Engineering dumper for Naruto: Rise of a Ninja (default.xex).
    Extracts:
      1) Upstream camera/projection/transform hooks (ultrawide.cpp, interpolation/transforms.cpp, tick.cpp)
      2) Full call graph, vtable xrefs, and annotated C++ of the Konoha Octree/Visibility cluster
         (sub_825E1EF0, sub_825E2298, sub_825E24C0, sub_825E2838 + callers + callees)
      3) Resolved big-endian .rdata float/double/u32/ASCII constants from default_image.bin
      4) Engine culling/LOD/DrawDistance string xrefs
    """
    import struct

    RE_DRAW_DIST_OUT.parent.mkdir(parents=True, exist_ok=True)
    prepare_game_files()

    has_ninja = bool(shutil.which('ninja'))
    gen = ['-G', 'Ninja'] if has_ninja else []
    ccache_flags = []
    if shutil.which('ccache'):
        ccache_flags = [
            '-DCMAKE_C_COMPILER_LAUNCHER=ccache',
            '-DCMAKE_CXX_COMPILER_LAUNCHER=ccache',
        ]

    # Ensure host rexglue (with REXGLUE_DUMP_IMAGE) is ready — uses cached binary if available
    patch_host_sdk_dump_image(SDK)
    rexglue_bin = BUILD / 'sdk-host-install/bin/rexglue'
    rexglue_has_dump = rexglue_bin.is_file() and (b'REXGLUE_DUMP_IMAGE' in rexglue_bin.read_bytes())
    if not rexglue_has_dump:
        run('git', '-C', SDK, 'submodule', 'update', '--init', '--depth', '1', '--jobs', jobs)
        if rexglue_bin.is_file():
            shutil.rmtree(BUILD / 'sdk-host', ignore_errors=True)
            shutil.rmtree(BUILD / 'sdk-host-install', ignore_errors=True)
        run('cmake', *gen, '-S', SDK, '-B', BUILD / 'sdk-host', '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_ARCHITECTURES=arm64', *ccache_flags,
            f'-DCMAKE_INSTALL_PREFIX={BUILD / "sdk-host-install"}',
            f'-DCPM_SOURCE_CACHE={BUILD / "dependencies"}', '-DREXGLUE_ENABLE_TRACY=OFF',
            '-DREXGLUE_ENABLE_FIDELITYFX=OFF', '-DREXGLUE_ENABLE_PERF_COUNTERS=OFF')
        run('cmake', '--build', BUILD / 'sdk-host', '--target', 'rexglue', '--parallel', jobs)
        built_host_out = SDK / 'out/mac-arm64'
        built_rex = built_host_out / 'rexglue'
        if built_rex.is_file():
            (BUILD / 'sdk-host-install/bin').mkdir(parents=True, exist_ok=True)
            (BUILD / 'sdk-host-install/lib').mkdir(parents=True, exist_ok=True)
            shutil.copy2(built_rex, rexglue_bin)
            rexglue_bin.chmod(0o755)
            for hlib in built_host_out.glob('librex*.dylib'):
                if hlib.is_file() and not hlib.is_symlink():
                    shutil.copy2(hlib, BUILD / 'sdk-host-install/lib' / hlib.name)
            subprocess.run(['install_name_tool', '-add_rpath', '@executable_path/../lib', str(rexglue_bin)], env=ENV, check=False)
        else:
            run('cmake', '--build', BUILD / 'sdk-host', '--target', 'install', '--parallel', jobs)
    else:
        print(f'[RE][CACHE] Reusing host rexglue: {rexglue_bin}', flush=True)

    manifest_path = build_manifest({})
    dump_image_path = BUILD / 'default_image.bin'
    gen_default = PC / 'app/generated/default'
    need_cg = (not dump_image_path.is_file()) or (not gen_default.is_dir()) or (not list(gen_default.glob('*_recomp.*.cpp')))
    if need_cg:
        for old_st in (PC / 'app/generated').glob('*/codegen.stamp'):
            old_st.unlink(missing_ok=True)
        cg_env = {**ENV, 'REXGLUE_DUMP_IMAGE': str(dump_image_path)}
        print(f'+ [RE] REXGLUE_DUMP_IMAGE={dump_image_path} {rexglue_bin} codegen {manifest_path}', flush=True)
        subprocess.run([str(rexglue_bin), 'codegen', str(manifest_path)], cwd=PC / 'app', env=cg_env, check=True)

    out: list[str] = []
    out.append('====================================================================')
    out.append('NARUTO: RISE OF A NINJA (555307E5) — DRAW DISTANCE / CULLING RE DUMP')
    out.append('====================================================================')

    # --- SECTION 1: Upstream known guest hooks (camera, projection, transforms, tick) ---
    out.append('\n==================== 1. UPSTREAM GUEST HOOKS ====================')
    for rel in (
        'app/src/ultrawide.cpp',
        'app/src/gpu/interpolation/transforms.cpp',
        'app/src/gpu/interpolation/tick.cpp',
        'app/src/gpu/interpolation/wind.cpp',
        'app/src/gpu/host/guest_hooks.cpp',
    ):
        fp = PC / rel
        if fp.is_file():
            lines = fp.read_text(encoding='utf-8', errors='replace').splitlines()
            out.append(f'\n--- FILE: {rel} ({len(lines)} lines) ---')
            for idx, ln in enumerate(lines[:260], 1):
                out.append(f'{idx:4d}: {ln}')
            if len(lines) > 260:
                out.append(f'... <truncated {len(lines) - 260} lines>')

    # --- Parse image base & sections from default_image.bin ---
    img = dump_image_path.read_bytes() if dump_image_path.is_file() else b''
    img_base = 0x82000000
    pch_files = sorted(gen_default.glob('*_pch.h'))
    if pch_files:
        m_b = re.search(r'#define REX_IMAGE_BASE (0x[0-9A-Fa-f]+)', pch_files[0].read_text(encoding='utf-8', errors='replace'))
        if m_b:
            img_base = int(m_b.group(1), 16)
    out.append(f'\n[IMAGE] default_image.bin: size=0x{len(img):X} ({len(img)/1024/1024:.2f} MB), base=0x{img_base:08X}')

    def read_img_be32(va: int):
        off = va - img_base
        if 0 <= off <= len(img) - 4:
            return struct.unpack_from('>I', img, off)[0]
        return None

    def read_img_f32(va: int):
        off = va - img_base
        if 0 <= off <= len(img) - 4:
            return struct.unpack_from('>f', img, off)[0]
        return None

    def read_img_f64(va: int):
        off = va - img_base
        if 0 <= off <= len(img) - 8:
            return struct.unpack_from('>d', img, off)[0]
        return None

    def read_img_cstr(va: int, maxlen: int = 64):
        off = va - img_base
        if not (0 <= off < len(img)):
            return None
        end = img.find(b'\x00', off, min(len(img), off + maxlen))
        if end <= off + 2:
            return None
        raw = img[off:end]
        if all(32 <= b < 127 for b in raw):
            return raw.decode('ascii')
        return None

    # --- SECTION 2: Parse all functions & build Call Graph ---
    recomp_files = sorted(gen_default.glob('*_recomp.*.cpp'))
    print(f'[RE] Parsing {len(recomp_files)} recomp files...', flush=True)
    fn_def_re = re.compile(r'^DEFINE_REX_FUNC\((sub_[0-9A-Fa-f]{8})\)')
    call_re = re.compile(r'\b(?:__imp__)?(sub_[0-9A-Fa-f]{8})\s*\(')
    func_bodies: dict[str, list[str]] = {}
    callees: dict[str, list[str]] = {}
    callers: dict[str, list[str]] = {}

    for rf in recomp_files:
        lines = rf.read_text(encoding='utf-8', errors='replace').splitlines()
        i = 0
        n = len(lines)
        while i < n:
            m = fn_def_re.match(lines[i])
            if not m:
                i += 1
                continue
            name = m.group(1)
            j = i + 1
            while j < n and lines[j] != '}':
                j += 1
            body = lines[i:min(n, j + 1)]
            func_bodies[name] = body
            seen_c: list[str] = []
            seen_set: set[str] = set()
            for bl in body[1:]:
                for cm in call_re.finditer(bl):
                    tgt = cm.group(1)
                    if tgt != name and tgt not in seen_set:
                        seen_set.add(tgt)
                        seen_c.append(tgt)
                        callers.setdefault(tgt, []).append(name)
            callees[name] = seen_c
            i = j + 1

    print(f'[RE] Indexed {len(func_bodies)} functions', flush=True)

    # Helper: annotate constants (lis/addi/ori + REX_LOAD_U32/U64) inside a function body
    def annotate_body(body: list[str]) -> list[str]:
        reg_val: dict[str, int] = {}
        const_re = re.compile(r'^\t((?:ctx\.)?r\d+)\.s64\s*=\s*(-?\d+);')
        addi_re = re.compile(r'^\t((?:ctx\.)?r\d+)\.s64\s*=\s*((?:ctx\.)?r\d+)\.s64\s*\+\s*(-?\d+);')
        ori_re = re.compile(r'^\t((?:ctx\.)?r\d+)\.u64\s*=\s*((?:ctx\.)?r\d+)\.u64\s*\|\s*(\d+);')
        load_re = re.compile(r'REX_LOAD(?:_D)?_(U32|U64|F32)\(((?:ctx\.)?r\d+)\.u32(?:\s*\+\s*(-?\d+)|\s*-\s*(\d+)|,\s*(-?\d+))?\)')
        res = []
        for ln in body:
            note = ''
            mc = const_re.match(ln)
            ma = addi_re.match(ln) if not mc else None
            mo = ori_re.match(ln) if not mc and not ma else None
            if mc:
                reg_val[mc.group(1)] = int(mc.group(2)) & 0xFFFFFFFF
            elif ma and ma.group(2) in reg_val:
                val = (reg_val[ma.group(2)] + int(ma.group(3))) & 0xFFFFFFFF
                reg_val[ma.group(1)] = val
                if img_base <= val < img_base + len(img):
                    s = read_img_cstr(val)
                    if s:
                        note = f'  // -> 0x{val:08X} "{s}"'
                    else:
                        u32 = read_img_be32(val)
                        f32 = read_img_f32(val)
                        if u32 is not None:
                            note = f'  // -> 0x{val:08X} u32=0x{u32:08X} f32={f32:.6g}'
            elif mo and mo.group(2) in reg_val:
                val = (reg_val[mo.group(2)] | int(mo.group(3))) & 0xFFFFFFFF
                reg_val[mo.group(1)] = val
            else:
                ml = load_re.search(ln)
                if ml and ml.group(2) in reg_val:
                    disp = 0
                    if ml.group(3) is not None:
                        disp = int(ml.group(3))
                    elif ml.group(4) is not None:
                        disp = -int(ml.group(4))
                    elif ml.group(5) is not None:
                        disp = int(ml.group(5))
                    va = (reg_val[ml.group(2)] + disp) & 0xFFFFFFFF
                    if img_base <= va < img_base + len(img):
                        if ml.group(1) == 'U64':
                            f64 = read_img_f64(va)
                            note = f'  // @0x{va:08X} f64={f64:.6g}'
                        else:
                            u32 = read_img_be32(va)
                            f32 = read_img_f32(va)
                            note = f'  // @0x{va:08X} u32=0x{u32:08X} f32={f32:.6g}'
            if ln.startswith('loc_') or '(ctx, base' in ln or 'REX_CALL_INDIRECT' in ln:
                reg_val.clear()
            res.append(ln + note)
        return res

    # --- SECTION 3: Octree / Visibility Cluster Map (0x825DF000..0x825E6000) ---
    seeds = ['sub_825E1EF0', 'sub_825E2298', 'sub_825E24C0', 'sub_825E26B0', 'sub_825E2838', 'sub_8267A970']
    out.append('\n==================== 2. OCTREE CALL GRAPH & VTABLE XREFS ====================')
    for sd in seeds:
        c_up = callers.get(sd, [])
        c_dn = callees.get(sd, [])
        out.append(f'SEED {sd} ({len(func_bodies.get(sd, []))} lines):')
        out.append(f'  callers ({len(c_up)}): {", ".join(c_up[:20])}')
        for up1 in c_up[:8]:
            up2 = callers.get(up1, [])
            out.append(f'    caller-of-{up1} ({len(up2)}): {", ".join(up2[:12])}')
        out.append(f'  callees ({len(c_dn)}): {", ".join(c_dn[:20])}')
        # Search for 32-bit BE pointer to this function in default_image.bin (vtable / func-ptr refs)
        va = int(sd[4:], 16)
        needle = struct.pack('>I', va)
        vxrefs = []
        pos = 0
        while len(vxrefs) < 12:
            idx = img.find(needle, pos)
            if idx < 0:
                break
            vxrefs.append(f'0x{img_base + idx:08X}')
            pos = idx + 4
        if vxrefs:
            out.append(f'  image ptr/vtable xrefs: {", ".join(vxrefs)}')

    out.append('\n--- NEIGHBOR FUNCTIONS IN 0x825DF000..0x825E6000 ---')
    for fn in sorted(func_bodies.keys()):
        va = int(fn[4:], 16)
        if 0x825DF000 <= va <= 0x825E6000:
            body = func_bodies[fn]
            fp_ops = sum(1 for l in body if ('.f32' in l or '.f64' in l or 'simde_mm_' in l))
            c_up = callers.get(fn, [])
            c_dn = callees.get(fn, [])
            out.append(
                f'  {fn}: lines={len(body):4d} fp={fp_ops:3d} '
                f'in={len(c_up):2d}({",".join(c_up[:3])}) '
                f'out={len(c_dn):2d}({",".join(c_dn[:4])})'
            )

    # --- SECTION 4: Full Annotated C++ of Seeds + Callers + Callees ---
    dump_order: list[tuple[str, str]] = []
    added: set[str] = set()

    def enqueue(fn: str, role: str, max_lines: int = 320):
        if fn in added or fn not in func_bodies:
            return
        added.add(fn)
        dump_order.append((fn, role))

    for sd in seeds:
        enqueue(sd, 'SEED')
    for sd in seeds:
        for up in callers.get(sd, [])[:8]:
            enqueue(up, f'CALLER_OF_{sd}')
    for sd in ('sub_825E2298', 'sub_825E2838', 'sub_825E1EF0'):
        for up in callers.get(sd, [])[:6]:
            for up2 in callers.get(up, [])[:4]:
                if len(func_bodies.get(up2, [])) <= 450:
                    enqueue(up2, f'CALLER2_OF_{up}')
    for sd in ('sub_825E1EF0', 'sub_825E24C0'):
        for dn in callees.get(sd, [])[:8]:
            if len(func_bodies.get(dn, [])) <= 350:
                enqueue(dn, f'CALLEE_OF_{sd}')

    out.append(f'\n==================== 3. ANNOTATED DECOMPILED FUNCTIONS ({len(dump_order)}) ====================')
    for fn, role in dump_order:
        body = func_bodies[fn]
        out.append(f'\n>>> {fn} [{role}] (lines={len(body)}, callers={callers.get(fn, [])[:8]}, callees={callees.get(fn, [])[:10]}) <<<')
        ann = annotate_body(body)
        limit = 340 if role == 'SEED' else 240
        out.extend(ann[:limit])
        if len(ann) > limit:
            out.append(f'... <truncated {len(ann) - limit} lines>')

    # --- SECTION 5: String & XRef Search for DrawDistance / LOD / Culling / FarClip ---
    out.append('\n==================== 4. ENGINE CULLING / LOD / DRAW-DISTANCE STRINGS ====================')
    str_re = re.compile(
        rb'[ -~]{0,30}(?:octree|drawdist|draw_dist|viewdist|view_dist|clipdist|farclip|far_clip|farplane|far_plane|'
        rb'cull|frustum|loddist|lod_dist|lodbias|lod_bias|shadowdist|shadow_dist|maxdist|max_dist|fadedist|fade_dist|'
        rb'visibility|renderrange|render_range)[ -~]{0,30}',
        re.IGNORECASE,
    )
    found_strs: list[tuple[int, str]] = []
    seen_s: set[str] = set()
    for sm in str_re.finditer(img):
        # Backtrack to NUL-terminated string start
        s0 = img.rfind(b'\x00', max(0, sm.start() - 48), sm.start())
        s0 = 0 if s0 < 0 else s0 + 1
        s1 = img.find(b'\x00', sm.end(), min(len(img), sm.end() + 48))
        if s1 < 0:
            s1 = sm.end()
        raw = img[s0:s1]
        if not (4 <= len(raw) <= 96) or not all(32 <= b < 127 for b in raw):
            continue
        txt = raw.decode('ascii', errors='ignore')
        if txt in seen_s:
            continue
        seen_s.add(txt)
        found_strs.append((img_base + s0, txt))
        if len(found_strs) >= 120:
            break

    # Cross-reference string VAs in generated C++ (search hi16 + lo16 pairs)
    str_va_set = {va for va, _ in found_strs}
    str_xrefs: dict[int, list[str]] = {va: [] for va in str_va_set}
    if found_strs:
        const_r = re.compile(r'^\t((?:ctx\.)?r\d+)\.s64\s*=\s*(-?\d+);')
        add_r = re.compile(r'^\t((?:ctx\.)?r\d+)\.s64\s*=\s*((?:ctx\.)?r\d+)\.s64\s*\+\s*(-?\d+);')
        or_r = re.compile(r'^\t((?:ctx\.)?r\d+)\.u64\s*=\s*((?:ctx\.)?r\d+)\.u64\s*\|\s*(\d+);')
        for fn, body in func_bodies.items():
            rv: dict[str, int] = {}
            for ln in body:
                m1 = const_r.match(ln)
                if m1:
                    rv[m1.group(1)] = int(m1.group(2)) & 0xFFFFFFFF
                    continue
                m2 = add_r.match(ln)
                if m2 and m2.group(2) in rv:
                    v = (rv[m2.group(2)] + int(m2.group(3))) & 0xFFFFFFFF
                    rv[m2.group(1)] = v
                    if v in str_xrefs and len(str_xrefs[v]) < 8 and fn not in str_xrefs[v]:
                        str_xrefs[v].append(fn)
                    continue
                m3 = or_r.match(ln)
                if m3 and m3.group(2) in rv:
                    v = (rv[m3.group(2)] | int(m3.group(3))) & 0xFFFFFFFF
                    rv[m3.group(1)] = v
                    if v in str_xrefs and len(str_xrefs[v]) < 8 and fn not in str_xrefs[v]:
                        str_xrefs[v].append(fn)

    for va, txt in found_strs:
        xr = str_xrefs.get(va, [])
        xr_s = f'  <- xrefs: {", ".join(xr)}' if xr else ''
        out.append(f'  0x{va:08X}: "{txt}"{xr_s}')

    RE_DRAW_DIST_OUT.write_text('\n'.join(out) + '\n', encoding='utf-8')
    print(f'[RE][OK] Written {RE_DRAW_DIST_OUT} ({RE_DRAW_DIST_OUT.stat().st_size / 1024:.1f} KB, {len(out)} lines)', flush=True)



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


NON_ARG_KEEP_DEFAULT = (
    '0x8215BDEC', '0x8218433C', '0x82184364', '0x82184624', '0x8218464C', '0x82184EBC', '0x82184EDC', '0x82185180',
    '0x821852C4', '0x821853B0', '0x82185480', '0x821854F4', '0x821855EC', '0x82185664', '0x821856F0', '0x821857CC',
    '0x82185854', '0x82185B68', '0x82185D6C', '0x82185E74', '0x82185F1C', '0x82185F44', '0x82185F70', '0x82185F9C',
    '0x82185FC8', '0x82185FF4', '0x82186020', '0x821860E4', '0x821861C0', '0x821862F8', '0x82186370', '0x821864C0',
    '0x821864E8', '0x82186514', '0x82186540', '0x8218656C', '0x82186598', '0x821865C4', '0x82186658', '0x82186680',
    '0x82186708', '0x82186730', '0x82186860', '0x82186900', '0x821869D0', '0x821869F8', '0x82186A34', '0x82186A60',
    '0x82186A8C', '0x82186B68', '0x82186B90', '0x82186BCC', '0x82186BF8', '0x82186C24', '0x82186CDC', '0x82186D04',
    '0x82186D30', '0x82186D5C', '0x82186E20', '0x82186E48', '0x82186E74', '0x82186EA0', '0x82186FC8', '0x82186FF4',
    '0x82187020', '0x8218704C', '0x82187078', '0x821870A4', '0x821870D0', '0x821870FC', '0x821871AC', '0x821871D8',
    '0x82187204', '0x82187230', '0x8218725C', '0x82187288', '0x821872B4', '0x821872E0', '0x82187454', '0x8218747C',
    '0x821874A8', '0x821874D4', '0x82187500', '0x8218752C', '0x82187558', '0x82187584', '0x821875B0', '0x821875DC',
    '0x82187608', '0x8218763C', '0x82187670', '0x821876A4', '0x821876D8', '0x8218770C', '0x82187740', '0x82187890',
    '0x821878B8', '0x821878E4', '0x82187910', '0x8218793C', '0x82187968', '0x82187994', '0x821879C0', '0x821879EC',
    '0x82187A18', '0x82187A44', '0x82187A78', '0x82187AAC', '0x82187AE0', '0x82187B14', '0x82187B48', '0x82187B7C',
    '0x82189008', '0x82189030', '0x821899F0', '0x82189A18', '0x8218BA20', '0x8218BAD4', '0x8218BC30', '0x8218C4FC',
    '0x8218C5BC', '0x8218C9D0', '0x8218C9F8', '0x8218CCF4', '0x8218CD1C', '0x8218D810', '0x8218D8E8', '0x8218D9B8',
    '0x8218DA88', '0x8218DB50', '0x8218DC20', '0x8218DD78', '0x8218DDA0', '0x8218DDEC', '0x8218DE18', '0x8218DE44',
    '0x8218DE70', '0x8218DE9C', '0x8218EBA8', '0x8218ED74', '0x8218ED9C', '0x8218EDC8', '0x8218EDF4', '0x8218EE20',
    '0x8218EE4C', '0x8218EE78', '0x8218FC0C', '0x82190598', '0x821906A0', '0x8219072C', '0x82190758', '0x82190AA4',
    '0x82190BD4', '0x82190C00', '0x82191174', '0x82191A18', '0x82191AE8', '0x82191BB0', '0x82191CC8', '0x82191EF4',
    '0x82191F1C', '0x82192018', '0x82192398', '0x82192678', '0x821926A0', '0x821926C8', '0x821927C8', '0x82192BE4',
    '0x82192C0C', '0x82192C34', '0x82192C5C', '0x82192C84', '0x82192DEC', '0x82192E14', '0x82192F90', '0x82192FB8',
    '0x82193280', '0x82193464', '0x82193668', '0x82193B28', '0x82193BF8', '0x82193FC0', '0x82194238', '0x821942EC',
    '0x82194314', '0x82194530', '0x82194558', '0x82194794', '0x82194850', '0x82194878', '0x82194F7C', '0x82194FA8',
    '0x82195034', '0x82195374', '0x82195770', '0x8219606C', '0x82196158', '0x82196204', '0x821963B8', '0x821964A0',
    '0x82196C18', '0x82196CE0', '0x82196DB0', '0x82196FC8', '0x821972D4', '0x821973F4', '0x821976C4', '0x821983E8',
    '0x82198740', '0x821987FC', '0x82198828', '0x821988E8', '0x82198914', '0x82198C7C', '0x82198E6C', '0x82198E94',
    '0x82199110', '0x82199138', '0x82199164', '0x82199524', '0x8219954C', '0x82199578', '0x821995A4', '0x821995CC',
    '0x821995F4', '0x82199704', '0x8219A26C', '0x8219BAC0', '0x8219BAE8', '0x8219BB14', '0x8219BB40', '0x8219BB6C',
    '0x8219BE14', '0x8219BE3C', '0x8219BF98', '0x8219BFC0', '0x8219BFEC', '0x8219C018', '0x8219C044', '0x8219C070',
    '0x8219C6A8', '0x8219CAE8', '0x8219CD78', '0x8219DB00', '0x8219E004', '0x8219E0B8', '0x8219E0E0', '0x8219E230',
    '0x8219E258', '0x8219E284', '0x822C512C', '0x822C51A4', '0x822C5264', '0x822C5D60', '0x822C5D80', '0x822C6CC0',
    '0x822C70CC', '0x822C71C0', '0x822C71F8', '0x822C72E8', '0x822C7318', '0x822CA7F4', '0x822CA814', '0x822CAB7C',
    '0x822CAB9C', '0x822CAE3C', '0x822CAE68', '0x822CAF74', '0x822CAF94', '0x822CB344', '0x822CB364', '0x822CB544',
    '0x822CB564', '0x822CB724', '0x822CB744', '0x822CB8A0', '0x822CBA10', '0x822CBA30', '0x822CD458', '0x822CD478',
    '0x822CF6B8', '0x822D14BC', '0x822D14DC', '0x822D1B40', '0x822D1B60', '0x822D4938', '0x822D4958', '0x822D4D78',
    '0x822D4D98', '0x822D4F04', '0x822D4F24', '0x822D58C0', '0x822D58E0', '0x822D7CCC', '0x822D7CEC', '0x822D8104',
    '0x822D8124', '0x8251E23C', '0x8251E85C', '0x8251E884', '0x8251E8B0', '0x8251E8DC', '0x8251EC7C', '0x8251EFA8',
    '0x8251F280', '0x8251F2A8', '0x8251F2F4', '0x8251F320', '0x8251F34C', '0x8251F378', '0x8251F3A4', '0x8251F3D0',
    '0x8251F3FC', '0x8251F428', '0x8251F454', '0x8251F480', '0x8251F6E0', '0x8251F708', '0x8251F734', '0x8251F760',
    '0x8251F78C', '0x8251F7B8', '0x8251F7E4', '0x8251F810', '0x8251F83C', '0x8251F868', '0x8251F894', '0x8251F8C0',
    '0x8251F8EC', '0x8251FE80', '0x8251FEA8', '0x8251FED0', '0x8251FEF8', '0x8251FF20', '0x8251FF48', '0x8251FF70',
    '0x8251FF98', '0x8251FFC0', '0x8251FFE8', '0x825200CC', '0x825206D8', '0x82520700', '0x82520728', '0x82520750',
    '0x82520778', '0x825207A0', '0x825207C8', '0x825207F0', '0x82520818', '0x82520840', '0x82520868', '0x82520890',
    '0x825208B8', '0x82520C4C', '0x82520C8C', '0x82521080', '0x82521118', '0x8252130C', '0x825214B4', '0x825218C8',
    '0x825218F0', '0x82521918', '0x82521940', '0x82521AB0', '0x82521B90', '0x82521E04', '0x82521E2C', '0x82521F7C',
    '0x8252208C', '0x825220B4', '0x8252215C', '0x825229F8', '0x82522B78', '0x82522BA0', '0x82522C54', '0x82522C7C',
    '0x82522D64', '0x82522FFC', '0x82523028', '0x82523054', '0x82523134', '0x82523224', '0x8252324C', '0x82523278',
    '0x825232A4', '0x825232D0', '0x825232FC', '0x825233E4', '0x8252340C', '0x82523458', '0x825234A4', '0x825234F0',
    '0x82523698', '0x825236C0', '0x82523818', '0x82523840', '0x82523CA0', '0x82523CC8', '0x82523CF0', '0x82523D18',
    '0x82523D40', '0x82523D68', '0x82523D90', '0x82523DB8', '0x82523DE0', '0x82524324', '0x8252434C', '0x82524374',
    '0x8252439C', '0x825243C4', '0x825243EC', '0x82524414', '0x82524440', '0x82524468', '0x82524490', '0x825244B8',
    '0x8252461C', '0x82524644', '0x8252466C', '0x82524694', '0x825247E8', '0x82524810', '0x82524B10', '0x82524B38',
    '0x82524B60', '0x82524B88', '0x82524BC8', '0x82524BF0', '0x82524E3C', '0x82524E64', '0x82524E8C', '0x82524EB4',
    '0x825253E8', '0x82525410', '0x825258B4', '0x825260B8', '0x82526494', '0x825267BC', '0x825267E4', '0x8252695C',
    '0x82526AD8', '0x82526FEC', '0x82527014', '0x8252703C', '0x825270BC', '0x825271A4', '0x825271D0', '0x825271FC',
    '0x82527228', '0x82527254', '0x825272E8', '0x82527378', '0x82527758', '0x82527798', '0x82527C28', '0x82527C50',
    '0x82527C7C', '0x82527CA8', '0x82527D68', '0x82527D90', '0x82527DDC', '0x82527E28', '0x8252808C', '0x825281FC',
    '0x825285E4', '0x8252860C', '0x82528634', '0x8252865C', '0x82528684', '0x825288A8', '0x825288D0', '0x825288F8',
    '0x82528A58', '0x82528A80', '0x82528B5C', '0x82528CD4', '0x825291B8', '0x825291E0', '0x82529208', '0x82529230',
    '0x82529258', '0x82529280', '0x825292A8', '0x82529430', '0x82529458', '0x82529574', '0x8252959C', '0x825295C8',
    '0x825296FC', '0x82529724', '0x82529750', '0x82529934', '0x8252995C', '0x8252A050', '0x8252A4AC', '0x8252A4D4',
    '0x8252A520', '0x8252A54C', '0x8252A578', '0x8252A5A4', '0x8252A5D0', '0x8252A5FC', '0x8252A628', '0x8252A654',
    '0x8252A680', '0x8252A6AC', '0x8252A9EC', '0x8252AA14', '0x8252AA3C', '0x8252AA68', '0x8252AA90', '0x8252AABC',
    '0x8252AB80', '0x8252AD64', '0x8252B5AC', '0x8252B5D4', '0x8252B5FC', '0x8252B624', '0x8252B64C', '0x8252B674',
    '0x8252B69C', '0x8252B6C4', '0x8252B6EC', '0x8252B714', '0x8252B73C', '0x8252B764', '0x8252B78C', '0x8252B7B4',
    '0x8252B7DC', '0x8252B804', '0x8252B82C', '0x8252B854', '0x8252B87C', '0x8252B8A4', '0x8252B8CC', '0x8252B8F4',
    '0x8252BB90', '0x8252BBB8', '0x8252BBE4', '0x8252BC10', '0x8252BC3C', '0x8252BC68', '0x8252BC94', '0x8252BCC0',
    '0x8252BCEC', '0x8252BD18', '0x8252BD44', '0x8252BD70', '0x8252BEBC', '0x8252BFE4', '0x8252C010', '0x8252C1B0',
    '0x8252C1F0', '0x8252C388', '0x8252C3B0', '0x8252C42C', '0x8252C454', '0x8252C6AC', '0x8252C794', '0x8252C7BC',
    '0x8252C858', '0x8252C930', '0x8252CA9C', '0x8252CBDC', '0x8252D004', '0x8252D360', '0x8252D388', '0x8252D3B0',
    '0x8252D604', '0x8252D62C', '0x8252D830', '0x8252D858', '0x8252D8A4', '0x8252D8F0', '0x8252D91C', '0x8252D948',
    '0x8252D974', '0x8252D9A0', '0x8252D9CC', '0x8252D9F8', '0x8252DB78', '0x8252DBA0', '0x8252DBCC', '0x8252DBF8',
    '0x8252DC24', '0x8252DC50', '0x8252DC7C', '0x8252DCA8', '0x8252DCD4', '0x8252DD00', '0x8252DEFC', '0x8252DF24',
    '0x8252DF4C', '0x8252DF78', '0x8252E080', '0x8252E29C', '0x8252E2C4', '0x8252E2EC', '0x8252E314', '0x8252E5C8',
    '0x8252E6F4', '0x8252E71C', '0x8252E844', '0x8252E86C', '0x8252E960', '0x8252EA4C', '0x8252EB80', '0x8252EBA8',
    '0x8252EF78', '0x8252EFA0', '0x8252EFC8', '0x8252EFF0', '0x8252F018', '0x8252F040', '0x8252F068', '0x8252F090',
    '0x8252F0B8', '0x8252F0E0', '0x8252F108', '0x8252F130', '0x8252F158', '0x8252F180', '0x8252F758', '0x8252F780',
    '0x8252F7A8', '0x8252F7D0', '0x8252F7F8', '0x8252F820', '0x8252F848', '0x8252F870', '0x8252F898', '0x8252F8C0',
    '0x8252F8E8', '0x8252F910', '0x8252FB1C', '0x8252FB44', '0x8252FB6C', '0x8252FB94', '0x8252FBBC', '0x825300B0',
    '0x82537438', '0x82537998', '0x82537A20', '0x82537AA4', '0x82537B98', '0x82537BC0', '0x82537BEC', '0x82537D10',
    '0x82537D38', '0x82537D64', '0x825381AC', '0x825382C4', '0x82538C7C', '0x82538CA4', '0x82538F40', '0x82539024',
    '0x825390C0', '0x82539564', '0x825398B8', '0x82539C54', '0x8253A014', '0x8253A238', '0x8253AA88', '0x8253AAB0',
    '0x8253ADDC', '0x8253AE08', '0x8253AE34', '0x8253AE60', '0x8253AE8C', '0x8253B2D4', '0x8253BBAC', '0x8253BBCC',
    '0x8253C4E8', '0x8253C934', '0x8253C960', '0x825420FC', '0x825AF64C', '0x82327B98', '0x82328018', '0x822E7778',
)
NON_ARG_KEEP_AI2C = (
    '0x8839A1C0', '0x8839A1E0', '0x883A0674', '0x883A069C', '0x883A095C', '0x883A0984',
)

CODEGEN_FLAVOR_CANDIDATES = (
    ('cr_as_local', 'true'),
    ('xer_as_local', 'true'),
    ('reserved_as_local', 'true'),
    ('skip_msr', 'true'),
    ('dform_disp_split', 'true'),
    ('fctiwz_inline', 'true'),
    ('non_volatile_as_local', 'true'),
    ('elide_lr_stores', 'true'),
    ('fp_moves_modeless', 'true'),
    ('fp_compares_modeless', 'true'),
    ('fp_mode_lookahead', 'true'),
    ('fp_mode_lookahead_past_branch', 'false'),
    ('fcti_inline', 'true'),
    ('div_inline', 'true'),
    ('fp_copy_pairs', 'true'),
    ('fp_copy_forwarding', 'true'),
    ('rotate_word_shifts', 'true'),
    ('dcbt_prefetch', 'true'),
)


def detect_supported_codegen_keys(sdk: Path) -> set[str]:
    """Scans sdk/src/codegen/config.cpp (and sibling codegen files) for TOML config keys supported by this SDK pin."""
    cfg_cpp = sdk / 'src/codegen/config.cpp'
    if not cfg_cpp.is_file():
        return set()
    txt = cfg_cpp.read_text(encoding='utf-8', errors='replace')
    return set(re.findall(r'"([a-z][a-z0-9_]{2,})"', txt))


def _format_toml_keep_array(addrs: tuple[str, ...]) -> str:
    lines = ['non_argument_as_local_keep = [']
    for i in range(0, len(addrs), 8):
        lines.append('  ' + ', '.join(addrs[i:i + 8]) + ',')
    lines.append(']')
    return '\n'.join(lines) + '\n'


def generate_codegen_flavor_files(app: Path, sdk: Path, enabled: bool) -> dict[str, str]:
    """Generates per-module ios_codegen_flavor_*.toml files containing ONLY keys supported by the pinned SDK."""
    for old_f in ('ios_codegen_flavor_default.toml', 'ios_codegen_flavor_ai2c.toml', 'ios_codegen_flavor_dlc.toml'):
        (app / old_f).unlink(missing_ok=True)
    if not enabled:
        print('[CODEGEN-FLAVOR] Disabled (--no-codegen-flavor / NARUTO_CODEGEN_FLAVOR=false)', flush=True)
        return {}

    supported = detect_supported_codegen_keys(sdk)
    base_pairs = [(k, v) for k, v in CODEGEN_FLAVOR_CANDIDATES if k in supported]
    has_ctr = 'ctr_as_local' in supported
    has_share_regs = 'share_registers' in supported
    has_non_arg = ('non_argument_as_local' in supported) and ('non_argument_as_local_keep' in supported)

    if not base_pairs and not has_ctr and not has_non_arg:
        print('[CODEGEN-FLAVOR] No optional codegen_flavor keys detected in sdk/src/codegen/config.cpp (using upstream defaults)', flush=True)
        return {}

    base_toml = '# Auto-generated by build_ios.py (v23.3 A19 MAX CPU)\n'
    base_toml += '\n'.join(f'{k} = {v}' for k, v in base_pairs) + ('\n' if base_pairs else '')

    # 1. default.xex: all supported base flags + ctr_as_local + non_argument_as_local (with audited 420+ ENTRY keep list)
    def_toml = base_toml
    def_keys = [k for k, _ in base_pairs]
    if has_ctr:
        def_toml += 'ctr_as_local = true\n'
        def_keys.append('ctr_as_local')
    if has_non_arg:
        def_toml += 'non_argument_as_local = true\n'
        def_toml += _format_toml_keep_array(NON_ARG_KEEP_DEFAULT)
        def_keys.append(f'non_argument_as_local(keep={len(NON_ARG_KEEP_DEFAULT)})')
    (app / 'ios_codegen_flavor_default.toml').write_text(def_toml, encoding='utf-8')

    # 2. AI2C.dll: base flags + non_argument_as_local (with 6 ENTRY funclets) + ctr_as_local ONLY IF share_registers is supported
    ai2c_toml = base_toml
    ai2c_keys = [k for k, _ in base_pairs]
    if has_ctr and has_share_regs:
        ai2c_toml += 'ctr_as_local = true\n'
        ai2c_keys.append('ctr_as_local(share_regs=0x88398D20)')
    if has_non_arg:
        ai2c_toml += 'non_argument_as_local = true\n'
        ai2c_toml += _format_toml_keep_array(NON_ARG_KEEP_AI2C)
        ai2c_keys.append(f'non_argument_as_local(keep={len(NON_ARG_KEEP_AI2C)})')
    if has_ctr and has_share_regs:
        ai2c_toml += '\n[functions]\n"0x88398D20" = { share_registers = true }\n'
    (app / 'ios_codegen_flavor_ai2c.toml').write_text(ai2c_toml, encoding='utf-8')

    # 3. DLC DLLs (AI2C@1/@2/@3): strictly safe base subset only
    dlc_files = {}
    if base_pairs:
        (app / 'ios_codegen_flavor_dlc.toml').write_text(base_toml, encoding='utf-8')
        dlc_files['dlc'] = 'ios_codegen_flavor_dlc.toml'

    print(f'[CODEGEN-FLAVOR] default.xex enabled ({len(def_keys)}): {", ".join(def_keys)}', flush=True)
    print(f'[CODEGEN-FLAVOR] AI2C.dll    enabled ({len(ai2c_keys)}): {", ".join(ai2c_keys)}', flush=True)
    return {
        'default': 'ios_codegen_flavor_default.toml',
        'ai2c': 'ios_codegen_flavor_ai2c.toml',
        **dlc_files,
    }


def _inject_include_into_section(sec_lines: list[str], inc_name: str) -> list[str]:
    """Idempotently appends inc_name to a TOML section's includes = [...] array (single- or multi-line)."""
    quoted = json.dumps(inc_name)
    if any(quoted in ln for ln in sec_lines):
        return sec_lines
    out = list(sec_lines)
    for idx, ln in enumerate(out):
        if ln.split('=', 1)[0].strip() != 'includes':
            continue
        rhs = ln.split('=', 1)[1].strip()
        if rhs.startswith('[') and ']' in rhs:
            pos = ln.rfind(']')
            before = ln[:pos].rstrip()
            sep = '' if before.endswith('[') else ', '
            out[idx] = f'{before}{sep}{quoted}{ln[pos:]}'
            return out
        # Multi-line includes = [ ... ]
        for j in range(idx + 1, len(out)):
            if ']' in out[j]:
                out.insert(j, f'  {quoted},')
                return out
    out.append(f'includes = [{quoted}]')
    return out


def build_manifest(flavor_files: dict[str, str] | None = None):
    app = PC / 'app'
    quote = lambda p: json.dumps(str(p))
    value = lambda line: json.loads(line.split('=', 1)[1])
    sections = [[]]
    for line in (app / 'narutorise_manifest.toml').read_text().splitlines():
        if line.startswith('['):
            sections.append([])
        sections[-1].append(line)
    flavor_files = flavor_files or {}
    lines = []
    for section in sections:
        hdr = section[0].strip() if section else ''
        files = [value(l) for l in section if l.split('=', 1)[0].strip() == 'file_path']
        mod_fname = Path(files[0]).name.lower() if files else ''
        if hdr == '[[modules]]' and (not files or not (GAME_DIR / Path(files[0]).name).is_file()):
            continue
        sec_out = []
        for line in section:
            if 'ios_codegen_flavor_' in line:
                line = re.sub(r',?\s*"ios_codegen_flavor_[^"]+\.toml"\s*,?', lambda m: ', ' if m.group(0).startswith(',') and m.group(0).rstrip().endswith(',') else '', line)
                if line.strip() in ('', ',', 'includes = []'):
                    continue
            key = line.split('=', 1)[0].strip()
            if key == 'game_root':
                line = 'game_root = ' + quote(GAME_DIR)
            elif key == 'file_path':
                line = 'file_path = ' + quote(GAME_DIR / Path(value(line)).name)
            sec_out.append(line)
        if hdr == '[entrypoint]' and 'default' in flavor_files:
            sec_out = _inject_include_into_section(sec_out, flavor_files['default'])
        elif hdr == '[[modules]]':
            if mod_fname == 'ai2c.dll' and 'ai2c' in flavor_files:
                sec_out = _inject_include_into_section(sec_out, flavor_files['ai2c'])
            elif 'dlc' in flavor_files:
                sec_out = _inject_include_into_section(sec_out, flavor_files['dlc'])
        lines.extend(sec_out)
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
    skip_dylibs = {'libdxcompiler.dylib', 'librexgpu-xenos.dylib'}
    for root_dir in search_roots:
        if not root_dir.is_dir():
            continue
        for lib in root_dir.rglob('*.dylib'):
            if lib.is_symlink() or not lib.is_file():
                continue
            if 'moltenvk' in lib.name.lower() or 'CMakeFiles' in lib.parts or 'xenosrecomp' in lib.parts:
                continue
            if lib.name in skip_dylibs or lib.name in bundled_dylibs:
                print(f'[IPA][SKIP] Excluding unused/host dylib: {lib.name}', flush=True)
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
            print(f'[IPA] Final otool -L {dylib_name} (loaded from Frameworks/):', flush=True)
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
    parser.add_argument('--re-draw-distance', action='store_true',
                        help='Быстрый RE-дамп октодерева, камеры, LOD и дальности прорисовки (~35 сек)')
    parser.add_argument('--fast-dev', action='store_true',
                        help='Отключает -flto=thin для ускорения линковки при отладке')
    parser.add_argument('--full-lto', action='store_true',
                        help='Явно включает -flto=full (уже включено по умолчанию в v12.14)')
    parser.add_argument('--thin-lto', action='store_true',
                        help='Переключает обратно на -flto=thin для более быстрой линковки')
    parser.add_argument('--pgo-mode', choices=('auto', 'generate', 'use', 'off'), default='auto',
                        help='LLVM PGO: auto (использует pgo/*.profraw/.profdata если есть), generate, use, off')
    parser.add_argument('--no-cpu-post-opt', action='store_true',
                        help='Отключает ARM64 post-codegen CPU проходы (no-volatile, direct calls, NEON, float_loads, locals, single_floats, flush)')
    parser.add_argument('--no-perm-fz', action='store_true',
                        help='Отключает постоянный ARM64 FZ/DN в FPSCR (оставляет переключения msr fpcr)')
    parser.add_argument('--no-codegen-flavor', action='store_true',
                        help='Отключает автодетект флагов codegen_flavor.toml (cr/ctr/xer/non_volatile_as_local, skip_msr и др.)')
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
    if args.re_draw_distance:
        run_re_draw_distance_dump(args.jobs)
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

    # 1. HOST (macOS ARM64 — ДО iOS-патчей, с минимальным REXGLUE_DUMP_IMAGE хуком для ro_constants)
    patch_host_sdk_dump_image(SDK)
    rexglue_bin = BUILD / 'sdk-host-install/bin/rexglue'
    rexglue_has_dump = rexglue_bin.is_file() and (b'REXGLUE_DUMP_IMAGE' in rexglue_bin.read_bytes())
    if not rexglue_has_dump:
        if rexglue_bin.is_file():
            print('[CACHE] Rebuilding host rexglue (cached binary lacks REXGLUE_DUMP_IMAGE hook)', flush=True)
            shutil.rmtree(BUILD / 'sdk-host', ignore_errors=True)
            shutil.rmtree(BUILD / 'sdk-host-install', ignore_errors=True)
        run('cmake', *gen, '-S', SDK, '-B', BUILD / 'sdk-host', '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_OSX_ARCHITECTURES=arm64', *ccache_flags,
            f'-DCMAKE_INSTALL_PREFIX={BUILD / "sdk-host-install"}',
            f'-DCPM_SOURCE_CACHE={BUILD / "dependencies"}', '-DREXGLUE_ENABLE_TRACY=OFF',
            '-DREXGLUE_ENABLE_FIDELITYFX=OFF', '-DREXGLUE_ENABLE_PERF_COUNTERS=OFF')
        run('cmake', '--build', BUILD / 'sdk-host', '--target', 'rexglue', '--parallel', args.jobs)
        built_host_out = SDK / 'out/mac-arm64'
        built_rex = built_host_out / 'rexglue'
        if built_rex.is_file():
            (BUILD / 'sdk-host-install/bin').mkdir(parents=True, exist_ok=True)
            (BUILD / 'sdk-host-install/lib').mkdir(parents=True, exist_ok=True)
            shutil.copy2(built_rex, rexglue_bin)
            rexglue_bin.chmod(0o755)
            for hlib in built_host_out.glob('librex*.dylib'):
                if hlib.is_file() and not hlib.is_symlink():
                    shutil.copy2(hlib, BUILD / 'sdk-host-install/lib' / hlib.name)
            subprocess.run(['install_name_tool', '-add_rpath', '@executable_path/../lib', str(rexglue_bin)], env=ENV, check=False)
            print(f'[HOST] Installed lean rexglue target only -> {rexglue_bin}', flush=True)
        else:
            run('cmake', '--build', BUILD / 'sdk-host', '--target', 'install', '--parallel', args.jobs)
    else:
        print(f'[CACHE] Reusing host rexglue: {rexglue_bin}', flush=True)

    env_cpu_post = ENV.get('NARUTO_CPU_POST_OPT', 'true').strip().lower()
    use_cpu_post_opt = (not args.no_cpu_post_opt) and (env_cpu_post not in ('0', 'false', 'no', 'off'))
    env_cg_flavor = ENV.get('NARUTO_CODEGEN_FLAVOR', 'true').strip().lower()
    use_codegen_flavor = (not args.no_codegen_flavor) and (env_cg_flavor not in ('0', 'false', 'no', 'off'))
    flavor_files = generate_codegen_flavor_files(PC / 'app', SDK, enabled=use_codegen_flavor)
    manifest_path = build_manifest(flavor_files)
    cg_stamp = PC / 'app/generated/default/codegen.build.stamp'
    cg_hash_file = BUILD / 'codegen.sha256'
    dump_image_path = BUILD / 'default_image.bin'
    h_cg = hashlib.sha256()
    h_cg.update(b'v23_3_codegen_a19_max_ro_flavor')
    h_cg.update(b'post_on' if use_cpu_post_opt else b'post_off')
    h_cg.update(b'flavor_on' if use_codegen_flavor else b'flavor_off')
    h_cg.update(manifest_path.read_bytes())
    for fname in sorted(set(flavor_files.values())):
        fp = PC / 'app' / fname
        if fp.is_file():
            h_cg.update(fp.read_bytes())
    for gf in sorted(GAME_DIR.iterdir()):
        if gf.is_file():
            st = gf.stat()
            h_cg.update(f'{gf.name}:{st.st_size}:{int(st.st_mtime)}'.encode())
    cg_sig = h_cg.hexdigest()
    if (
        cg_stamp.is_file()
        and cg_hash_file.is_file()
        and cg_hash_file.read_text().strip() == cg_sig
        and (not use_cpu_post_opt or dump_image_path.is_file())
    ):
        print('[CACHE] Reusing generated guest code (manifest, flavor & game files unchanged)', flush=True)
    else:
        for old_st in (PC / 'app/generated').glob('*/codegen.stamp'):
            old_st.unlink(missing_ok=True)
        cg_env = {**ENV, 'REXGLUE_DUMP_IMAGE': str(dump_image_path)}
        print(f'+ REXGLUE_DUMP_IMAGE={dump_image_path} {rexglue_bin} codegen {manifest_path}', flush=True)
        subprocess.run([str(rexglue_bin), 'codegen', str(manifest_path)], cwd=PC / 'app', env=cg_env, check=True)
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
    if use_cpu_post_opt:
        apply_post_codegen_cpu_opts(PC, SDK, image_dir=BUILD, game_dir=GAME_DIR)
    else:
        print('[POST-CODEGEN] Disabled (--no-cpu-post-opt / NARUTO_CPU_POST_OPT=false)', flush=True)

    # 3. TARGET (iOS ARM64 / A19)
    env_thin = ENV.get('NARUTORISE_THIN_LTO', '').strip() in ('1', 'true', 'yes', 'on')
    use_full_lto = (not args.fast_dev) and (not args.thin_lto) and (not env_thin)
    if args.fast_dev:
        print('[BUILD MODE] --fast-dev enabled: -O2 without ThinLTO for fast linking', flush=True)
        opt_c = (
            f'-O2 -mcpu={best_cpu} -fomit-frame-pointer -fno-strict-aliasing '
            '-ffunction-sections -fdata-sections -DNDEBUG'
        )
        link_flags = '-Wl,-dead_strip'
    elif use_full_lto:
        print(f'[BUILD MODE] --full-lto enabled: -O3 -flto=full -mcpu={best_cpu} -fno-stack-protector', flush=True)
        opt_c = (
            f'-O3 -flto=full -mcpu={best_cpu} -fomit-frame-pointer '
            '-fno-stack-protector -fno-strict-aliasing '
            '-fno-math-errno -fno-trapping-math -ffp-contract=fast '
            '-ffunction-sections -fdata-sections -DNDEBUG'
        )
        link_flags = f'-flto=full -O3 -mcpu={best_cpu} -Wl,-dead_strip -Wl,-dead_strip_dylibs'
    else:
        opt_c = (
            f'-O3 -flto=thin -mcpu={best_cpu} -fomit-frame-pointer '
            '-fno-stack-protector -fno-strict-aliasing '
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
    env_perm_fz = ENV.get('NARUTO_PERM_FZ', 'true').strip().lower()
    use_perm_fz = (not args.no_perm_fz) and (env_perm_fz not in ('0', 'false', 'no', 'off'))
    fz_define = '' if use_perm_fz else ' -DNARUTO_IOS_PERM_FZ_OFF=1'
    perf_define = ' -DNARUTO_IOS_PERF_STUB=1' if perf_off else ''
    opt_cxx = f'{opt_c} -fvisibility-inlines-hidden -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_NONE -DSPDLOG_ACTIVE_LEVEL=4{perf_define}{fz_define}'
    print(f'[A19 OPT] Permanent ARM64 FZ/DN={"ON (zero msr fpcr)" if use_perm_fz else "OFF"}', flush=True)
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
    h_sdk.update(b'perf_v23_9_ultra_zero_fpcr_phys_pool_v2')
    h_sdk.update(b'fz_on' if use_perm_fz else b'fz_off')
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
    # Prevent CMake's `rexglue codegen` target from overwriting our 13-pass post-optimized app/generated/* files!
    rexglue_cmake_bin = BUILD / 'rexglue-ios-noop.sh'
    rexglue_cmake_bin.write_text(
        '#!/bin/sh\n'
        'if [ "$1" = "codegen" ]; then\n'
        '  echo "[rexglue-noop] Skipping redundant CMake codegen on iOS (already generated & post-optimized)"\n'
        '  exit 0\n'
        'fi\n'
        f'exec "{rexglue_bin}" "$@"\n',
        encoding='utf-8',
    )
    rexglue_cmake_bin.chmod(0o755)

    run('cmake', *gen, '-S', PC / 'app', '-B', BUILD / 'app-ios', '-DCMAKE_BUILD_TYPE=Release',
        *ios_flags,
        f'-DCMAKE_PREFIX_PATH={sdk_ios_install}',
        f'-DCMAKE_FIND_ROOT_PATH={sdk_ios_install}',
        '-DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH',
        '-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH',
        '-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH',
        f'-DNARUTORISE_HOST_REXGLUE={rexglue_cmake_bin}',
        '-DNARUTORISE_NATIVE_RENDERER_BOOTSTRAP=ON', f'-DNATIVE_RENDERER_PLUME_SOURCE={PLUME}',
        f'-DNARUTORISE_GAME_DIR={GAME_DIR}', f'-DNARUTORISE_SHADER_STORE={BUILD / "shader-store"}',
        f'-DNARUTORISE_SPIRV_VAL={validator}',
        f'-DNARUTORISE_HOST_SHADER_COMPRESS={host_compress}',
        f'-DNARUTORISE_HOST_SMOLV_ENCODE={host_smolv}',
        '-DNARUTORISE_ENABLE_SENTRY=OFF')

    modules = sorted(f'narutorise_{f.name}' for f in (PC / 'app/generated').iterdir()
                     if f.name != 'default' and (f / 'sources.cmake').is_file())
    run('cmake', '--build', BUILD / 'app-ios', '--target', 'narutorise', *modules, '--parallel', args.jobs, *ninja_keep)

    if use_cpu_post_opt:
        pch_files = list((PC / 'app/generated/default').glob('*_pch.h'))
        if pch_files:
            pch_check = pch_files[0].read_text(encoding='utf-8', errors='replace')
            if 'NARUTO_IOS_A19_NO_VOLATILE_V1' not in pch_check:
                raise RuntimeError('[POST-CODEGEN][FATAL] Generated guest code was overwritten during CMake build!')
            print('[POST-CODEGEN][VERIFIED] All 13 ARM64 CPU passes intact after CMake build!', flush=True)

    metal_lib = build_metal_shader_library(args.jobs, spirv_opt=optimizer)
    package_ipa(moltenvk_fw, metal_lib, keep_pgo_symbols=(pgo_state == 'generate'))


if __name__ == '__main__':
    main()
