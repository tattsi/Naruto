#!/usr/bin/env python3
"""Offline SPIR-V -> MSL 3.0 -> iOS Apple A19 .metallib compiler for Naruto: Rise of a Ninja."""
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
    # Locate the entry point signature: (vertex|fragment|kernel) <ret> <fn_name>(<params>)
    pat = re.compile(
        rf'((?:vertex|fragment|kernel)\s+[A-Za-z0-9_<>:*\s]+\b{re.escape(fn_name)}\s*\()([\s\S]*?)(\)\s*\{{)',
        re.MULTILINE,
    )
    m = pat.search(msl)
    if not m:
        raise ValueError(f'Entry point {fn_name} not found in translated MSL')

    prefix, params, suffix = m.group(1), m.group(2), m.group(3)
    info = {'sets': [], 'push_rewritten': False, 'aux_buffers': []}

    # Split top-level comma-separated parameters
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
            # Push constants struct -> pin deterministically to [[buffer(4)]]
            p = re.sub(r'\[\[buffer\(\d+\)\]\]', '[[buffer(4)]]', p, count=1)
            info['push_rewritten'] = True
        else:
            info['aux_buffers'].append((buf_idx, p.strip()))
        new_parts.append(p)

    patched = msl[:m.start()] + prefix + ','.join(new_parts) + suffix + msl[m.end():]
    return patched, info


def compile_one_shader(task):
    spv_path, work_dir, spirv_cross, metal_cmd = task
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

    cmd = [
        spirv_cross,
        str(spv_path),
        '--msl',
        '--msl-version', '30000',
        '--msl-ios',
        '--msl-argument-buffers',
        '--msl-argument-buffer-tier', '2',
        '--msl-device-argument-buffer', '0',
        '--msl-device-argument-buffer', '1',
        '--msl-device-argument-buffer', '2',
        '--msl-device-argument-buffer', '3',
        '--msl-device-argument-buffer', '4',
        '--msl-device-argument-buffer', '5',
        '--msl-force-active-argument-buffer-resources',
        '--msl-decoration-binding',
        '--rename-entry-point', 'main', fn_name, stage,
    ]
    if stage == 'vert':
        cmd.append('--flip-vert-y')

    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        return (stem, stage, None, f'spirv-cross failed: {res.stderr.strip()}', None)

    try:
        msl_src, info = normalize_entry_point_buffers(res.stdout, fn_name)
    except Exception as exc:
        return (stem, stage, None, f'normalize failed: {exc}', None)

    msl_path.write_text(msl_src, encoding='utf-8')
    mres = subprocess.run(
        [*metal_cmd, '-c', str(msl_path), '-o', str(air_path)],
        capture_output=True,
        text=True,
    )
    if mres.returncode != 0:
        return (stem, stage, None, f'metal compile failed: {mres.stderr.strip()}', info)

    sig_line = ''
    for line in msl_src.splitlines():
        if fn_name in line and ('vertex ' in line or 'fragment ' in line):
            sig_line = line.strip()
            break
    set_structs = re.findall(r'struct\s+spvDescriptorSet(?:Buffer)?\d+[\s\S]*?\};', msl_src)
    return (stem, stage, str(air_path), None, {'info': info, 'sig': sig_line, 'structs': set_structs})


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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--spv-dir', type=Path, required=True)
    parser.add_argument('--passes-metal', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--work', type=Path, required=True)
    parser.add_argument('--store', type=Path, default=None)
    parser.add_argument('--jobs', type=int, default=os.cpu_count() or 4)
    args = parser.parse_args()

    spv_files = sorted(args.spv_dir.glob('*.spv'))
    if not spv_files:
        raise SystemExit(f'[METAL][FATAL] No .spv files found in {args.spv_dir}')

    # Compute deterministic cache hash over all .spv + metal_passes.metal + this script
    h = hashlib.sha256()
    h.update(Path(__file__).read_bytes())
    h.update(args.passes_metal.read_bytes())
    for p in spv_files:
        h.update(p.name.encode())
        h.update(p.read_bytes())
    sig = h.hexdigest()[:16]

    cached = (args.store / f'NarutoShaders-{sig}.metallib') if args.store else None
    if cached and cached.is_file():
        args.out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(cached, args.out)
        print(f'[METAL][CACHE] Reused {cached.name} ({args.out.stat().st_size / 1024:.1f} KB)', flush=True)
        return

    spirv_cross = ensure_spirv_cross()
    ver = subprocess.run([spirv_cross, '--version'], capture_output=True, text=True).stdout.strip()
    print(f'[METAL] spirv-cross: {spirv_cross} ({ver})', flush=True)

    metal_cmd = [
        'xcrun', '-sdk', 'iphoneos', 'metal',
        '-std=metal3.0',
        '-mios-version-min=18.0',
        '-O2',
        '-ffast-math',
        '-Wno-unused-variable',
    ]

    if args.work.exists():
        shutil.rmtree(args.work)
    args.work.mkdir(parents=True, exist_ok=True)

    # 1. Compile native Metal pass shaders
    passes_air = args.work / 'naruto_passes.air'
    subprocess.run([*metal_cmd, '-c', str(args.passes_metal), '-o', str(passes_air)], check=True)
    air_files = [str(passes_air)]

    # 2. Translate & compile all game shaders in parallel
    tasks = [(str(p), str(args.work), spirv_cross, metal_cmd) for p in spv_files]
    errors = []
    aux_hits = 0
    vs_samples = []
    ps_samples = []

    with ProcessPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        futs = [pool.submit(compile_one_shader, t) for t in tasks]
        for fut in as_completed(futs):
            stem, stage, air_path, err, meta = fut.result()
            if err:
                errors.append(f'{stem} ({stage}): {err}')
            elif air_path:
                air_files.append(air_path)
                if meta:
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

    # 3. Link all .air into single NarutoShaders.metallib
    args.out.parent.mkdir(parents=True, exist_ok=True)
    sorted_airs = sorted(air_files)
    try:
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        target_nofile = min(hard, 16384) if hard != resource.RLIM_INFINITY else 16384
        if soft < target_nofile:
            resource.setrlimit(resource.RLIMIT_NOFILE, (target_nofile, hard))
    except Exception:
        pass
    try:
        link_rc = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metallib', *sorted_airs, '-o', str(args.out)]).returncode
    except OSError:
        link_rc = 1
    if link_rc != 0:
        print('[METAL][WARN] Direct metallib link failed, falling back to metal-ar (.metalar)...', flush=True)
        ar_path = args.work / 'naruto_all.metalar'
        if ar_path.exists():
            ar_path.unlink()
        chunk_size = 200
        for idx in range(0, len(sorted_airs), chunk_size):
            subprocess.run(
                ['xcrun', '-sdk', 'iphoneos', 'metal-ar', 'rcs', str(ar_path), *sorted_airs[idx:idx + chunk_size]],
                check=True,
            )
        subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metallib', str(ar_path), '-o', str(args.out)], check=True)
    print(f'[METAL][OK] Built {args.out} ({len(air_files)} modules, {args.out.stat().st_size / 1024:.1f} KB)', flush=True)

    if cached:
        cached.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(args.out, cached)


if __name__ == '__main__':
    main()
