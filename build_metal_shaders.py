#!/usr/bin/env python3
"""Offline SPIR-V -> MSL 3.2/3.0 -> iOS Apple A19 .metallib compiler for Naruto: Rise of a Ninja (v19 MAX-TBDR)."""
import argparse
from concurrent.futures import ProcessPoolExecutor, as_completed
import hashlib
import os
from pathlib import Path
import re
import resource
import shutil
import struct
import subprocess
import sys


def sanitize_fn_name(stem: str) -> str:
    return 'msl_' + re.sub(r'[^A-Za-z0-9_]', '_', stem)


def detect_spirv_stage(spv_bytes: bytes) -> str:
    """Reads OpEntryPoint (opcode 15) execution model from SPIR-V binary."""
    if len(spv_bytes) < 20 or struct.unpack_from('<I', spv_bytes, 0)[0] != 0x07230203:
        raise ValueError('Invalid SPIR-V magic')
    words = struct.unpack_from(f'<{len(spv_bytes) // 4}I', spv_bytes, 0)
    at = 5
    nwords = len(words)
    while at < nwords:
        hdr = words[at]
        count = hdr >> 16
        op = hdr & 0xFFFF
        if count == 0 or at + count > nwords:
            break
        if op == 15 and count >= 4:  # OpEntryPoint
            model = words[at + 1]
            if model == 0:
                return 'vert'
            if model == 4:
                return 'frag'
            if model == 5:
                return 'comp'
        at += count
    raise ValueError('No OpEntryPoint found in SPIR-V')


def normalize_entry_point_buffers(msl: str, fn_name: str) -> tuple[str, dict]:
    """Pins spvDescriptorSet0..3 to [[buffer(0..3)]] and PushConstants to [[buffer(4)]]
    in the entry-point parameter list so the Metal backend has a 100% fixed ABI."""
    pat = re.compile(
        rf'((?:vertex|fragment|kernel)\s+[A-Za-z0-9_<>:*\s]+\b{re.escape(fn_name)}\s*\()([\s\S]*?)(\)\s*\{{)',
        re.MULTILINE,
    )
    m = pat.search(msl)
    if not m:
        raise ValueError(f'Entry point {fn_name} not found in translated MSL')

    prefix, params, suffix = m.group(1), m.group(2), m.group(3)
    info = {'sets': [], 'push_rewritten': False, 'aux_buffers': []}

    parts = []
    depth = 0
    start = 0
    for idx, ch in enumerate(params):
        if ch in '(<[':
            depth += 1
        elif ch in ')>]':
            depth -= 1
        elif ch == ',' and depth == 0:
            parts.append(params[start:idx])
            start = idx + 1
    parts.append(params[start:])

    new_parts = []
    for p in parts:
        bm = re.search(r'\[\[buffer\((\d+)\)\]\]', p)
        if not bm:
            new_parts.append(p)
            continue
        buf_idx = int(bm.group(1))
        set_m = re.search(r'\bspvDescriptorSet(?:Buffer)?(\d+)\b', p)
        if set_m:
            set_idx = int(set_m.group(1))
            info['sets'].append(set_idx)
            p = re.sub(r'\[\[buffer\(\d+\)\]\]', f'[[buffer({set_idx})]]', p, count=1)
        elif 'spvSwizzleBuffer' in p or 'spvBufferSizeBuffer' in p or 'spvDynamicOffsets' in p:
            info['aux_buffers'].append((buf_idx, p.strip()))
        elif 'constant ' in p and '&' in p:
            p = re.sub(r'\[\[buffer\(\d+\)\]\]', '[[buffer(4)]]', p, count=1)
            info['push_rewritten'] = True
        else:
            info['aux_buffers'].append((buf_idx, p.strip()))
        new_parts.append(p)

    patched = msl[:m.start()] + prefix + ','.join(new_parts) + suffix + msl[m.end():]
    return patched, info


def inject_invariant_position(msl: str) -> tuple[str, bool]:
    """Marks vertex shader [[position]] output as [[position, invariant]] so depth-only
    and color passes compute bit-identical depth values on Apple10 GPU (eliminates shadow Z-fighting)."""
    if 'invariant' in msl and '[[position' in msl:
        return msl, False
    updated, n = re.subn(r'\[\[position\]\]', '[[position, invariant]]', msl)
    return updated, (n > 0)


_STRICT_PS_PAT = re.compile(
    r'\[\[depth\(|depth2d|depthcube|sample_compare|as_type<|discard_fragment|'
    r'\b(?:dfdx|dfdy|fwidth|isnan|isinf|floor|fract|ceil|round)\s*\(|'
    r'\b(?:step|smoothstep)\s*\('
)
_CMP_OP_PAT = re.compile(r'(?:<=|>=|(?<!-)\s<\s|\s>\s)')


def is_safe_fast_math_ps(msl: str, stem: str, mode: str, fast_mask: str) -> bool:
    """Conservatively decides whether a fragment shader can safely use -ffast-math.
    All VS, depth/shadow/alpha-test/derivative/float-compare PS stay strictly -fno-fast-math."""
    if mode == 'off':
        return False
    if fast_mask:
        # Bisect support: comma-separated hex prefixes or 'hash%N==K'
        if fast_mask.startswith('mod:'):
            parts = fast_mask.split(':')
            if len(parts) == 3:
                try:
                    mod_n, mod_k = int(parts[1]), int(parts[2])
                    h = int(hashlib.sha256(stem.encode()).hexdigest()[:8], 16)
                    if (h % max(1, mod_n)) != mod_k:
                        return False
                except ValueError:
                    pass
        else:
            prefixes = [x.strip().lower() for x in fast_mask.split(',') if x.strip()]
            low = stem.lower()
            if prefixes and not any(low.startswith(px) or px in low for px in prefixes):
                return False
    if mode == 'all':
        return True
    # 'safe' mode: reject anything touching depth, bit-casts, discard, derivatives, or float comparisons
    if _STRICT_PS_PAT.search(msl):
        return False
    # Strip preprocessor & template brackets before checking float comparison ops
    body_idx = msl.find('{')
    body = msl[body_idx:] if body_idx >= 0 else msl
    body_no_tpl = re.sub(r'[A-Za-z0-9_]+<[^>]+>', '', body)
    if _CMP_OP_PAT.search(body_no_tpl):
        return False
    return True


def detect_metal_toolchain_flags(work_dir: Path, spirv_cross: str, sample_spv: Path | None = None):
    """Probes Xcode metal & spirv-cross capabilities for highest safe iOS 18 / A19 MSL optimization."""
    probe_src = work_dir / '_probe.metal'
    probe_air = work_dir / '_probe.air'
    probe_src.write_text(
        '#include <metal_stdlib>\nusing namespace metal;\n'
        'struct _POut { float4 pos [[position, invariant]]; };\n'
        'vertex _POut _p(uint v [[vertex_id]]) { _POut o; o.pos = float4(float(v)); return o; }\n',
        encoding='utf-8',
    )

    metal_ver = subprocess.run(
        ['xcrun', '-sdk', 'iphoneos', 'metal', '--version'],
        capture_output=True, text=True,
    ).stdout.strip()
    sc_help = subprocess.run([spirv_cross, '--help'], capture_output=True, text=True).stdout

    best_std = 'metal3.0'
    best_msl_ver = '30000'
    supports_invariant = False
    for std_flag, msl_num in (('metal3.2', '30200'), ('metal3.1', '30100'), ('metal3.0', '30000')):
        r = subprocess.run(
            ['xcrun', '-sdk', 'iphoneos', 'metal', f'-std={std_flag}', '-mios-version-min=18.0',
             '-O2', '-c', str(probe_src), '-o', str(probe_air)],
            capture_output=True, text=True,
        )
        if r.returncode == 0:
            best_std = std_flag
            best_msl_ver = msl_num
            supports_invariant = True
            break

    if not supports_invariant:
        probe_src.write_text(
            '#include <metal_stdlib>\nusing namespace metal;\n'
            'vertex float4 _p(uint v [[vertex_id]]) { return float4(float(v)); }\n',
            encoding='utf-8',
        )
        for std_flag, msl_num in (('metal3.2', '30200'), ('metal3.1', '30100'), ('metal3.0', '30000')):
            r = subprocess.run(
                ['xcrun', '-sdk', 'iphoneos', 'metal', f'-std={std_flag}', '-mios-version-min=18.0',
                 '-O2', '-c', str(probe_src), '-o', str(probe_air)],
                capture_output=True, text=True,
            )
            if r.returncode == 0:
                best_std = std_flag
                best_msl_ver = msl_num
                break

    opt_flag = '-O2'
    r_o3 = subprocess.run(
        ['xcrun', '-sdk', 'iphoneos', 'metal', f'-std={best_std}', '-mios-version-min=18.0',
         '-O3', '-c', str(probe_src), '-o', str(probe_air)],
        capture_output=True, text=True,
    )
    if r_o3.returncode == 0:
        opt_flag = '-O3'

    strict_math: list[str] = []
    r_nfm = subprocess.run(
        ['xcrun', '-sdk', 'iphoneos', 'metal', f'-std={best_std}', '-mios-version-min=18.0',
         opt_flag, '-fno-fast-math', '-c', str(probe_src), '-o', str(probe_air)],
        capture_output=True, text=True,
    )
    if r_nfm.returncode == 0:
        strict_math.append('-fno-fast-math')

    fast_math: list[str] = []
    r_fm = subprocess.run(
        ['xcrun', '-sdk', 'iphoneos', 'metal', f'-std={best_std}', '-mios-version-min=18.0',
         opt_flag, '-ffast-math', '-c', str(probe_src), '-o', str(probe_air)],
        capture_output=True, text=True,
    )
    if r_fm.returncode == 0:
        fast_math.append('-ffast-math')

    probe_src.unlink(missing_ok=True)
    probe_air.unlink(missing_ok=True)

    base_cmd = [
        'xcrun', '-sdk', 'iphoneos', 'metal',
        f'-std={best_std}',
        '-mios-version-min=18.0',
        opt_flag,
        '-Wno-unused-variable',
    ]
    metal_cmd_strict = [*base_cmd, *strict_math]
    metal_cmd_fast = [*base_cmd, *fast_math] if fast_math else metal_cmd_strict

    extra_sc_flags: list[str] = []
    if '--msl-force-native-arrays' in sc_help:
        extra_sc_flags.append('--msl-force-native-arrays')
    if '--msl-ios-use-simdgroup-functions' in sc_help:
        extra_sc_flags.append('--msl-ios-use-simdgroup-functions')

    if sample_spv and sample_spv.is_file():
        candidates = [v for v in ('30200', '30100', '30000') if int(v) <= int(best_msl_ver)]
        for cand_ver in candidates:
            r_sc = subprocess.run(
                [spirv_cross, str(sample_spv), '--msl', '--msl-version', cand_ver, '--msl-ios',
                 '--msl-argument-buffers', '--msl-argument-buffer-tier', '2'],
                capture_output=True, text=True,
            )
            if r_sc.returncode == 0:
                best_msl_ver = cand_ver
                break

    print(
        f'[METAL][OPT] Selected -std={best_std} (sc_msl={best_msl_ver}) {opt_flag} '
        f'invariant={int(supports_invariant)} strict={strict_math or ["default"]} '
        f'fast={fast_math or ["default"]} | sc_extra={extra_sc_flags}',
        flush=True,
    )
    return metal_cmd_strict, metal_cmd_fast, best_msl_ver, extra_sc_flags, metal_ver, supports_invariant


def compile_one_shader(task):
    (
        spv_path, work_dir, spirv_cross, spirv_opt,
        metal_cmd_strict, metal_cmd_fast, msl_ver, extra_sc_flags,
        supports_invariant, fast_math_ps_mode, fast_mask, overrides_dir,
    ) = task
    spv_path = Path(spv_path)
    work_dir = Path(work_dir)
    stem = spv_path.stem
    fn_name = sanitize_fn_name(stem)
    msl_path = work_dir / f'{fn_name}.metal'
    air_path = work_dir / f'{fn_name}.air'

    spv_bytes = spv_path.read_bytes()
    stage = detect_spirv_stage(spv_bytes)
    if stage not in ('vert', 'frag'):
        return (stem, stage, None, None, None)

    # Check manual shader override in shader_overrides/
    override_used = False
    msl_override = None
    if overrides_dir:
        od = Path(overrides_dir)
        for cand in (od / f'{fn_name}.metal', od / f'{stem}.metal'):
            if cand.is_file():
                msl_override = cand.read_text(encoding='utf-8')
                override_used = True
                break

    def translate_and_compile(src_spv: Path, allow_fast_math: bool):
        if override_used and msl_override is not None:
            msl_s = msl_override
            inf = {'sets': [], 'push_rewritten': False, 'aux_buffers': [], 'override': True}
        else:
            cmd = [
                spirv_cross,
                str(src_spv),
                '--msl',
                '--msl-version', msl_ver,
                '--msl-ios',
                '--msl-argument-buffers',
                '--msl-argument-buffer-tier', '2',
                '--msl-device-argument-buffer', '0',
                '--msl-device-argument-buffer', '1',
                '--msl-device-argument-buffer', '2',
                '--msl-device-argument-buffer', '3',
                '--msl-force-active-argument-buffer-resources',
                '--msl-decoration-binding',
                *extra_sc_flags,
                '--rename-entry-point', 'main', fn_name, stage,
            ]
            if stage == 'vert':
                cmd.append('--flip-vert-y')
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0 and extra_sc_flags:
                cmd_fb = [c for c in cmd if c not in extra_sc_flags]
                res = subprocess.run(cmd_fb, capture_output=True, text=True)
            if res.returncode != 0:
                return None, None, f'spirv-cross failed: {res.stderr.strip()}', False, False
            try:
                msl_s, inf = normalize_entry_point_buffers(res.stdout, fn_name)
            except Exception as exc:
                return None, None, f'normalize failed: {exc}', False, False

        inv_applied = False
        if stage == 'vert' and supports_invariant:
            msl_s, inv_applied = inject_invariant_position(msl_s)

        use_fast = False
        if allow_fast_math and stage == 'frag' and not override_used:
            use_fast = is_safe_fast_math_ps(msl_s, stem, fast_math_ps_mode, fast_mask)
        elif override_used and stage == 'frag' and '/* FAST_MATH */' in msl_s:
            use_fast = True

        msl_path.write_text(msl_s, encoding='utf-8')
        chosen_cmd = metal_cmd_fast if use_fast else metal_cmd_strict
        mres = subprocess.run(
            [*chosen_cmd, '-c', str(msl_path), '-o', str(air_path)],
            capture_output=True,
            text=True,
        )
        if mres.returncode != 0 and inv_applied:
            # Safety fallback if [[position, invariant]] fails on an unusual VS
            msl_s = msl_s.replace('[[position, invariant]]', '[[position]]')
            inv_applied = False
            msl_path.write_text(msl_s, encoding='utf-8')
            mres = subprocess.run(
                [*chosen_cmd, '-c', str(msl_path), '-o', str(air_path)],
                capture_output=True,
                text=True,
            )
        if mres.returncode != 0:
            return None, inf, f'metal compile failed: {mres.stderr.strip()}', inv_applied, use_fast
        return msl_s, inf, None, inv_applied, use_fast

    # v16: spirv-opt -O is NEVER run on VS (and disabled globally unless explicitly requested via --enable-spirv-opt)
    spv_optimized = False
    msl_src = info = err_msg = None
    inv_applied = used_fast = False
    if spirv_opt and stage == 'frag' and not override_used:
        opt_spv = work_dir / f'{fn_name}.opt.spv'
        r_opt = subprocess.run(
            [spirv_opt, '-O', str(spv_path), '-o', str(opt_spv)],
            capture_output=True, text=True,
        )
        if r_opt.returncode == 0 and opt_spv.is_file():
            msl_src, info, err_msg, inv_applied, used_fast = translate_and_compile(opt_spv, allow_fast_math=True)
            if err_msg is None:
                spv_optimized = True

    if not spv_optimized:
        msl_src, info, err_msg, inv_applied, used_fast = translate_and_compile(spv_path, allow_fast_math=True)
        if err_msg is not None:
            return (stem, stage, None, err_msg, info)

    sig_line = ''
    for line in msl_src.splitlines():
        if fn_name in line and ('vertex ' in line or 'fragment ' in line):
            sig_line = line.strip()
            break
    set_structs = re.findall(r'struct\s+spvDescriptorSet(?:Buffer)?\d+[\s\S]*?\};', msl_src)
    samples_cnt = msl_src.count('.sample(') + msl_src.count('.read(') if stage == 'frag' else 0
    has_disc = ('discard_fragment(' in msl_src) if stage == 'frag' else False
    f4_cnt = msl_src.count('float4 ') if stage == 'frag' else 0
    return (
        stem, stage, str(air_path), None,
        {
            'info': info, 'sig': sig_line, 'structs': set_structs,
            'opt': spv_optimized, 'inv': inv_applied, 'fast': used_fast, 'ovr': override_used,
            'samples': samples_cnt, 'disc': has_disc, 'f4': f4_cnt,
        },
    )


def ensure_spirv_cross() -> str:
    found = shutil.which('spirv-cross')
    if found:
        return found
    for cand in ('/opt/homebrew/bin/spirv-cross', '/usr/local/bin/spirv-cross'):
        if Path(cand).is_file():
            return cand
    brew = shutil.which('brew') or ('/opt/homebrew/bin/brew' if Path('/opt/homebrew/bin/brew').is_file() else None)
    if brew:
        print('[METAL] Installing spirv-cross via Homebrew...', flush=True)
        subprocess.run([brew, 'install', 'spirv-cross'], check=True)
        found = shutil.which('spirv-cross') or '/opt/homebrew/bin/spirv-cross'
        if Path(found).is_file():
            return found
    raise RuntimeError('spirv-cross not found and could not be installed via Homebrew!')


def pack_metalar(air_files: list[str], ar_path: Path):
    if ar_path.exists():
        ar_path.unlink()
    chunk_size = 200
    for idx in range(0, len(air_files), chunk_size):
        subprocess.run(
            ['xcrun', '-sdk', 'iphoneos', 'metal-ar', 'rcs', str(ar_path), *air_files[idx:idx + chunk_size]],
            check=True,
        )


def link_metallib_from_archive(game_ar: Path, passes_air: Path, work_dir: Path, out_lib: Path):
    """Links precompiled game_shaders.metalar + freshly compiled naruto_passes.air into out_lib."""
    out_lib.parent.mkdir(parents=True, exist_ok=True)
    rc = subprocess.run(
        ['xcrun', '-sdk', 'iphoneos', 'metallib', str(game_ar), str(passes_air), '-o', str(out_lib)],
        capture_output=True, text=True,
    ).returncode
    if rc != 0:
        merged_ar = work_dir / 'naruto_merged.metalar'
        shutil.copy2(game_ar, merged_ar)
        subprocess.run(
            ['xcrun', '-sdk', 'iphoneos', 'metal-ar', 'rcs', str(merged_ar), str(passes_air)],
            check=True,
        )
        subprocess.run(
            ['xcrun', '-sdk', 'iphoneos', 'metallib', str(merged_ar), '-o', str(out_lib)],
            check=True,
        )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--spv-dir', type=Path, required=True)
    parser.add_argument('--passes-metal', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--work', type=Path, required=True)
    parser.add_argument('--store', type=Path, default=None)
    parser.add_argument('--spirv-opt', type=Path, default=None)
    parser.add_argument('--enable-spirv-opt', action='store_true',
                        help='Opt-in spirv-opt -O on fragment shaders (OFF by default to prevent shadow flicker)')
    parser.add_argument('--fast-math-ps', choices=('safe', 'off', 'all'), default='safe',
                        help='Per-shader -ffast-math for fragment shaders: safe (pure-color PS only), off, all')
    parser.add_argument('--overrides-dir', type=Path, default=None,
                        help='Optional directory with manual shader_overrides/<name>.metal files')
    parser.add_argument('--jobs', type=int, default=os.cpu_count() or 4)
    args = parser.parse_args()

    try:
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        target_nofile = min(hard, 16384) if hard != resource.RLIM_INFINITY else 16384
        if soft < target_nofile:
            resource.setrlimit(resource.RLIMIT_NOFILE, (target_nofile, hard))
    except Exception:
        pass

    if args.work.exists():
        shutil.rmtree(args.work)
    args.work.mkdir(parents=True, exist_ok=True)

    spirv_cross = ensure_spirv_cross()
    sc_ver = subprocess.run([spirv_cross, '--version'], capture_output=True, text=True).stdout.strip()
    spirv_opt_str = None
    spv_opt_ver = 'disabled-v18'
    if args.enable_spirv_opt:
        if args.spirv_opt and args.spirv_opt.is_file():
            spirv_opt_str = str(args.spirv_opt)
        elif shutil.which('spirv-opt'):
            spirv_opt_str = shutil.which('spirv-opt')
        if spirv_opt_str:
            spv_opt_ver = subprocess.run([spirv_opt_str, '--version'], capture_output=True, text=True).stdout.strip()
    fast_mask = os.environ.get('NARUTO_FAST_MASK', '').strip()
    overrides_dir = args.overrides_dir if (args.overrides_dir and args.overrides_dir.is_dir()) else None
    print(
        f'[METAL] v18 spirv-cross: {spirv_cross} ({sc_ver}) | spirv-opt: {spirv_opt_str or "DISABLED (shadow-safe)"} '
        f'| fast_math_ps={args.fast_math_ps} mask={fast_mask or "none"} overrides={overrides_dir or "none"}',
        flush=True,
    )

    spv_files = sorted(args.spv_dir.glob('*.spv')) if args.spv_dir.is_dir() else []
    sample_spv = spv_files[0] if spv_files else None
    (
        metal_cmd_strict, metal_cmd_fast, msl_ver, extra_sc_flags, metal_ver, supports_invariant,
    ) = detect_metal_toolchain_flags(args.work, spirv_cross, sample_spv)

    script_bytes = Path(__file__).read_bytes()
    passes_bytes = args.passes_metal.read_bytes()

    h_tc = hashlib.sha256()
    h_tc.update(b'v18_ultimate_shadow_safe_invariant')
    h_tc.update(script_bytes)
    h_tc.update(metal_ver.encode())
    h_tc.update(sc_ver.encode())
    h_tc.update(spv_opt_ver.encode())
    h_tc.update(' '.join(metal_cmd_strict).encode())
    h_tc.update(' '.join(metal_cmd_fast).encode())
    h_tc.update(msl_ver.encode())
    h_tc.update(' '.join(extra_sc_flags).encode())
    h_tc.update(f'inv={int(supports_invariant)}|fm={args.fast_math_ps}|mask={fast_mask}'.encode())
    if overrides_dir:
        for ov in sorted(overrides_dir.glob('*.metal')):
            h_tc.update(ov.name.encode())
            h_tc.update(ov.read_bytes())
    tc_sig = h_tc.hexdigest()[:16]

    passes_sig = hashlib.sha256(passes_bytes + tc_sig.encode()).hexdigest()[:16]
    game_ar_cache = (args.store / f'game_shaders-{tc_sig}.metalar') if args.store else None

    # Fast path 1: reused CMake shader-store -> ONLY accept EXACT tc_sig match (never stale v15.1 spirv-opt archive!)
    if not spv_files:
        if game_ar_cache and game_ar_cache.is_file():
            ar_key = game_ar_cache.stem
            fast_cached_lib = args.store / f'NarutoShaders-{ar_key}-{passes_sig}.metallib'
            if fast_cached_lib.is_file():
                args.out.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(fast_cached_lib, args.out)
                print(f'[METAL][CACHE] Exact hit {fast_cached_lib.name} ({args.out.stat().st_size / 1024:.1f} KB)', flush=True)
                return
            print(f'[METAL][FAST-RELINK] Recompiling {args.passes_metal.name} (-ffast-math) against exact {game_ar_cache.name}...', flush=True)
            passes_air = args.work / 'naruto_passes.air'
            subprocess.run([*metal_cmd_fast, '-c', str(args.passes_metal), '-o', str(passes_air)], check=True)
            link_metallib_from_archive(game_ar_cache, passes_air, args.work, args.out)
            shutil.copy2(args.out, fast_cached_lib)
            print(f'[METAL][OK] Fast-relinked {args.out} ({args.out.stat().st_size / 1024:.1f} KB)', flush=True)
            return
        raise SystemExit(
            f'[METAL][FATAL] No .spv files in {args.spv_dir} and exact {game_ar_cache} missing! '
            f'Clear shader-store cache or bump cache key so fresh .spv files are generated.'
        )

    h_spv = hashlib.sha256()
    h_spv.update(tc_sig.encode())
    for p in spv_files:
        h_spv.update(p.name.encode())
        h_spv.update(p.read_bytes())
    game_sig = h_spv.hexdigest()[:16]
    full_sig = hashlib.sha256((game_sig + passes_sig).encode()).hexdigest()[:16]

    cached = (args.store / f'NarutoShaders-{full_sig}.metallib') if args.store else None
    if cached and cached.is_file() and game_ar_cache and game_ar_cache.is_file():
        args.out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(cached, args.out)
        print(f'[METAL][CACHE] Reused {cached.name} ({args.out.stat().st_size / 1024:.1f} KB)', flush=True)
        return

    # 1. Compile native Metal pass shaders (metal_passes.metal) with -ffast-math (100% safe hand-written half4 passes)
    passes_air = args.work / 'naruto_passes.air'
    subprocess.run([*metal_cmd_fast, '-c', str(args.passes_metal), '-o', str(passes_air)], check=True)

    # 2. Translate & compile all game shaders in parallel
    game_ar_work = args.work / 'game_shaders.metalar'
    game_ar_sig_file = (args.store / f'game_shaders-{tc_sig}.sig') if args.store else None
    if game_ar_cache and game_ar_cache.is_file() and game_ar_sig_file and game_ar_sig_file.is_file() \
            and game_ar_sig_file.read_text().strip() == game_sig:
        print(f'[METAL][FAST-RELINK] Game shaders unchanged ({game_sig}), relinking with fresh {args.passes_metal.name}', flush=True)
        shutil.copy2(game_ar_cache, game_ar_work)
        game_count = -1
    else:
        tasks = [
            (
                str(p), str(args.work), spirv_cross, spirv_opt_str,
                metal_cmd_strict, metal_cmd_fast, msl_ver, extra_sc_flags,
                supports_invariant, args.fast_math_ps, fast_mask,
                str(overrides_dir) if overrides_dir else None,
            )
            for p in spv_files
        ]
        game_airs = []
        errors = []
        aux_hits = 0
        opt_hits = 0
        inv_hits = 0
        fast_hits = 0
        ovr_hits = 0
        vs_count = 0
        ps_count = 0
        vs_samples = []
        ps_samples = []
        heavy_ps = []

        with ProcessPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            futs = [pool.submit(compile_one_shader, t) for t in tasks]
            for fut in as_completed(futs):
                stem, stage, air_path, err, meta = fut.result()
                if err:
                    errors.append(f'{stem} ({stage}): {err}')
                elif air_path:
                    game_airs.append(air_path)
                    if stage == 'vert':
                        vs_count += 1
                    elif stage == 'frag':
                        ps_count += 1
                        if meta:
                            score = meta.get('samples', 0) * 10 + (25 if meta.get('disc') else 0) + meta.get('f4', 0)
                            heavy_ps.append((score, stem, meta.get('samples', 0), meta.get('disc', False), meta.get('f4', 0), meta.get('fast', False)))
                    if meta:
                        if meta.get('opt'):
                            opt_hits += 1
                        if meta.get('inv'):
                            inv_hits += 1
                        if meta.get('fast'):
                            fast_hits += 1
                        if meta.get('ovr'):
                            ovr_hits += 1
                        if meta['info'].get('aux_buffers'):
                            aux_hits += 1
                        has_sets = bool(meta['info'].get('sets'))
                        if stage == 'vert' and (len(vs_samples) < 2 or (has_sets and not any(x[2].get('sets') for x in vs_samples))):
                            if len(vs_samples) >= 2:
                                vs_samples[-1] = (stem, meta['sig'], meta['info'], meta.get('structs') or [])
                            else:
                                vs_samples.append((stem, meta['sig'], meta['info'], meta.get('structs') or []))
                        elif stage == 'frag' and (len(ps_samples) < 2 or (has_sets and not any(x[2].get('sets') for x in ps_samples))):
                            if len(ps_samples) >= 2:
                                ps_samples[-1] = (stem, meta['sig'], meta['info'], meta.get('structs') or [])
                            else:
                                ps_samples.append((stem, meta['sig'], meta['info'], meta.get('structs') or []))

        printed_struct = False
        for s in vs_samples + ps_samples:
            print(f'[METAL][SAMPLE] {s[0]}: {s[1]} | {s[2]}', flush=True)
            if s[3] and not printed_struct:
                printed_struct = True
                for st in s[3]:
                    print(f'[METAL][STRUCT] {st}', flush=True)
        if aux_hits:
            print(f'[METAL][WARN] {aux_hits} shader(s) had extra aux buffers (check sample log)', flush=True)

        if errors:
            print(f'[METAL][FATAL] {len(errors)}/{len(spv_files)} shaders failed to compile:', flush=True)
            for e in errors[:20]:
                print('  ', e, flush=True)
            raise SystemExit(1)

        game_count = len(game_airs)
        print(
            f'[METAL][V19] Compiled {game_count} shaders (VS={vs_count} invariant={inv_hits}, '
            f'PS={ps_count} fastMath={fast_hits} strict={ps_count - fast_hits}, '
            f'spirvOpt={opt_hits}, overrides={ovr_hits})',
            flush=True,
        )
        if heavy_ps:
            heavy_ps.sort(reverse=True)
            print('[METAL][HEAVY_PS] Top 12 heaviest fragment shaders (score, stem, samples, discard, float4, fastMath):', flush=True)
            for sc, st, smp, dsc, f4, fm in heavy_ps[:12]:
                print(f'  score={sc:3d} {st} samples={smp} discard={int(dsc)} float4={f4} fast={int(fm)}', flush=True)
        pack_metalar(sorted(game_airs), game_ar_work)
        if game_ar_cache:
            game_ar_cache.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(game_ar_work, game_ar_cache)
            if game_ar_sig_file:
                game_ar_sig_file.write_text(game_sig)

    # 3. Link game_shaders.metalar + naruto_passes.air into NarutoShaders.metallib
    link_metallib_from_archive(game_ar_work, passes_air, args.work, args.out)
    label = f'{game_count} game + 1 pass' if game_count >= 0 else 'cached game + fresh pass'
    print(f'[METAL][OK] Built {args.out} ({label}, {args.out.stat().st_size / 1024:.1f} KB)', flush=True)

    if args.store:
        args.store.mkdir(parents=True, exist_ok=True)
        if cached:
            shutil.copy2(args.out, cached)
        shutil.copy2(args.out, args.store / f'NarutoShaders-{tc_sig}-{passes_sig}.metallib')


if __name__ == '__main__':
    main()
