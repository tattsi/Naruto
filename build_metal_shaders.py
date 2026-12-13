#!/usr/bin/env python3
"""Offline SPIR-V -> MSL 3.2/3.0 -> iOS Apple A19 .metallib compiler for Naruto: Rise of a Ninja (v20.0 FAST-MATH + FP16)."""
import argparse
from concurrent.futures import ProcessPoolExecutor, as_completed
import hashlib
import os
from pathlib import Path
import re
import resource
import shutil
import struct
from collections import Counter
import subprocess
import sys
import time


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


# v23.4: Exact depth/NaN/scalar-RT fast-math gate.
# XenosRecomp emits as_type<> and step() in nearly 100% of PS (which previously forced fastMath=0/1809).
# In Metal, -ffast-math does not alter bitwise as_type<> reinterprets or step() comparisons;
# only depth outputs, depth samplers, isnan/isinf checks, and scalar R32F shadow/depth outputs need strict IEEE math.
_DEPTH_PS_PAT = re.compile(r'\[\[depth\(|depth2d|depthcube|sample_compare')
_NAN_PS_PAT = re.compile(r'\b(?:isnan|isinf)\s*\(')
_SCALAR_COLOR_OUT_PAT = re.compile(r'\bfloat\s+\w+\s*\[\[color\(0\)\]\]')
_FP16_FORBID_PAT = re.compile(
    r'\[\[depth\(|depth2d|depthcube|sample_compare|\b(?:isnan|isinf)\s*\('
)
_ULTRA_STRICT_PS_PAT = re.compile(
    r'\[\[depth\(|depth2d|depthcube|sample_compare|as_type<|discard_fragment|'
    r'\b(?:dfdx|dfdy|fwidth|isnan|isinf|floor|fract|ceil|round|step|smoothstep)\s*\('
)


def is_safe_fast_math_ps(msl: str, stem: str, mode: str, fast_mask: str) -> tuple[bool, str]:
    """Decides whether a fragment shader uses -ffast-math; returns (use_fast, reason).
    All VS stay strictly -fno-fast-math + invariant."""
    if mode == 'off':
        return False, 'off'
    if fast_mask:
        if fast_mask.startswith('mod:'):
            parts = fast_mask.split(':')
            if len(parts) == 3:
                try:
                    mod_n, mod_k = int(parts[1]), int(parts[2])
                    h = int(hashlib.sha256(stem.encode()).hexdigest()[:8], 16)
                    if (h % max(1, mod_n)) != mod_k:
                        return False, 'mask'
                except ValueError:
                    pass
        else:
            prefixes = [x.strip().lower() for x in fast_mask.split(',') if x.strip()]
            low = stem.lower()
            if prefixes and not any(low.startswith(px) or px in low for px in prefixes):
                return False, 'mask'
    if mode == 'all':
        return True, 'all'
    if mode == 'strict':
        return (False, 'ultra') if _ULTRA_STRICT_PS_PAT.search(msl) else (True, 'ok')
    # 'safe' (v23.4 default): protect depth outputs/samplers, NaN/Inf checks, and scalar R32F outputs
    if _DEPTH_PS_PAT.search(msl):
        return False, 'depth'
    if _NAN_PS_PAT.search(msl):
        return False, 'nan'
    if _SCALAR_COLOR_OUT_PAT.search(msl):
        return False, 'scalar'
    return True, 'ok'


# SPIR-V opcodes for exact SSA-graph RelaxedPrecision (FP16) injection
_OP_EXT_INST = 12
_OP_TYPE_FLOAT = 22
_OP_TYPE_VECTOR = 23
_OP_TYPE_POINTER = 32
_OP_VARIABLE = 59
_OP_LOAD = 61
_OP_STORE = 62
_OP_ACCESS_CHAIN = 65
_OP_IN_BOUNDS_ACCESS_CHAIN = 66
_OP_DECORATE = 71
_OP_VECTOR_SHUFFLE = 79
_OP_COMPOSITE_CONSTRUCT = 80
_OP_COMPOSITE_EXTRACT = 81
_OP_COMPOSITE_INSERT = 82
_OP_IMAGE_SAMPLE_IMPLICIT_LOD = 87
_OP_IMAGE_SAMPLE_EXPLICIT_LOD = 88
_OP_IMAGE_SAMPLE_DREF_IMPLICIT_LOD = 89
_OP_IMAGE_SAMPLE_DREF_EXPLICIT_LOD = 90
_OP_IMAGE_SAMPLE_PROJ_IMPLICIT_LOD = 91
_OP_IMAGE_SAMPLE_PROJ_EXPLICIT_LOD = 92
_OP_IMAGE_SAMPLE_PROJ_DREF_IMPLICIT_LOD = 93
_OP_IMAGE_SAMPLE_PROJ_DREF_EXPLICIT_LOD = 94
_OP_IMAGE_FETCH = 95
_OP_IMAGE_GATHER = 96
_OP_IMAGE_DREF_GATHER = 97
_OP_IMAGE_READ = 98
_OP_CONVERT_F_TO_U = 109
_OP_CONVERT_F_TO_S = 110
_OP_BITCAST = 124
_OP_FNEGATE = 127
_OP_FADD = 129
_OP_FSUB = 131
_OP_FMUL = 133
_OP_FDIV = 136
_OP_FREM = 140
_OP_FMOD = 141
_OP_VECTOR_TIMES_SCALAR = 142
_OP_DOT = 148
_OP_SELECT = 169
_OP_DPDX = 207
_OP_DPDY = 208
_OP_FWIDTH = 209
_OP_DPDX_FINE = 210
_OP_DPDY_FINE = 211
_OP_FWIDTH_FINE = 212
_OP_DPDX_COARSE = 213
_OP_DPDY_COARSE = 214
_OP_FWIDTH_COARSE = 215
_OP_PHI = 245

_PRE_TYPE_OPS = {
    17, 10, 11, 14, 15, 16, 331,
    7, 4, 3, 2, 5, 6, 330,
    71, 72, 73, 74, 75, 332, 5632, 5633,
}
_ARITH_PROMOTABLE_OPS = {
    _OP_FNEGATE, _OP_FADD, _OP_FSUB, _OP_FMUL,
    _OP_VECTOR_TIMES_SCALAR, _OP_DOT, _OP_SELECT, _OP_PHI,
    _OP_VECTOR_SHUFFLE, _OP_COMPOSITE_CONSTRUCT, _OP_COMPOSITE_EXTRACT, _OP_COMPOSITE_INSERT,
}
_IMAGE_COLOR_SAMPLE_OPS = {
    _OP_IMAGE_SAMPLE_IMPLICIT_LOD, _OP_IMAGE_SAMPLE_EXPLICIT_LOD,
    _OP_IMAGE_SAMPLE_PROJ_IMPLICIT_LOD, _OP_IMAGE_SAMPLE_PROJ_EXPLICIT_LOD,
    _OP_IMAGE_FETCH, _OP_IMAGE_READ,
}
_IMAGE_DREF_OPS = {
    _OP_IMAGE_SAMPLE_DREF_IMPLICIT_LOD, _OP_IMAGE_SAMPLE_DREF_EXPLICIT_LOD,
    _OP_IMAGE_SAMPLE_PROJ_DREF_IMPLICIT_LOD, _OP_IMAGE_SAMPLE_PROJ_DREF_EXPLICIT_LOD,
    _OP_IMAGE_DREF_GATHER,
}
_DERIV_OPS = {
    _OP_DPDX, _OP_DPDY, _OP_FWIDTH,
    _OP_DPDX_FINE, _OP_DPDY_FINE, _OP_FWIDTH_FINE,
    _OP_DPDX_COARSE, _OP_DPDY_COARSE, _OP_FWIDTH_COARSE,
}


def inject_spirv_relaxed_precision(spv_bytes: bytes, tier: str = 'full', decorate_vars: bool = False) -> tuple[bytes, int]:
    """Injects SPIR-V OpDecorate %id RelaxedPrecision into the SSA graph before spirv-cross --msl.
    - Keeps ALL UV coordinates, LOD/bias/grad, shadow Dref, screen derivatives, bitcasts,
      address math, FragDepth, and [[stage_in]] inputs in exact FP32.
    - Decorates remaining color/lighting/fog/toon float32 ALU + image samples + color outputs
      so spirv-cross natively generates 100% type-safe MSL half/half2/half3/half4 with 'h' literals."""
    if len(spv_bytes) < 20 or (len(spv_bytes) & 3) != 0:
        return spv_bytes, 0
    words = list(struct.unpack(f'<{len(spv_bytes) // 4}I', spv_bytes))
    if words[0] != 0x07230203:
        return spv_bytes, 0

    n = len(words)
    float32_types: set[int] = set()
    vec_float32_types: set[int] = set()
    ptr_to_float_out: set[int] = set()
    ptr_to_float_fn: set[int] = set()
    already_relaxed: set[int] = set()
    builtin_vars: set[int] = set()
    frag_depth_vars: set[int] = set()
    output_color_vars: set[int] = set()
    func_float_vars: set[int] = set()
    local_float_ptrs: set[int] = set()
    out_color_ptrs: set[int] = set()

    res_type_of: dict[int, int] = {}
    op_of: dict[int, int] = {}
    deps_of: dict[int, list[int]] = {}
    keep_fp32: set[int] = set()

    insert_pos = 5
    seen_post_annot = False

    at = 5
    while at < n:
        w = words[at]
        wc = w >> 16
        op = w & 0xFFFF
        if wc == 0 or at + wc > n:
            return spv_bytes, 0
        if not seen_post_annot:
            if op in _PRE_TYPE_OPS:
                insert_pos = at + wc
            else:
                seen_post_annot = True

        if op == _OP_DECORATE and wc >= 3:
            tid, dec = words[at + 1], words[at + 2]
            if dec == 0:
                already_relaxed.add(tid)
            elif dec == 11 and wc >= 4:
                builtin_vars.add(tid)
                if words[at + 3] == 22:  # BuiltIn FragDepth
                    frag_depth_vars.add(tid)
        elif op == _OP_TYPE_FLOAT and wc >= 3 and words[at + 2] == 32:
            float32_types.add(words[at + 1])
        elif op == _OP_TYPE_VECTOR and wc >= 4:
            if words[at + 2] in float32_types:
                vec_float32_types.add(words[at + 1])
        elif op == _OP_TYPE_POINTER and wc >= 4:
            sc, elem_ty = words[at + 2], words[at + 3]
            if elem_ty in vec_float32_types and sc == 3:  # Vector color Output only (keep scalar R32Float depth FP32)
                ptr_to_float_out.add(words[at + 1])
            elif (elem_ty in float32_types or elem_ty in vec_float32_types) and sc == 7:  # Function
                ptr_to_float_fn.add(words[at + 1])
        elif op == _OP_VARIABLE and wc >= 4:
            ty, rid, sc = words[at + 1], words[at + 2], words[at + 3]
            if sc == 3 and ty in ptr_to_float_out and rid not in builtin_vars:
                output_color_vars.add(rid)
                out_color_ptrs.add(rid)
            elif sc == 7 and ty in ptr_to_float_fn:
                func_float_vars.add(rid)
                local_float_ptrs.add(rid)
            elif sc == 1:  # Input ([[stage_in]] must stay float4 to match VS)
                keep_fp32.add(rid)
        elif op == _OP_STORE and wc >= 3:
            ptr_id, val_id = words[at + 1], words[at + 2]
            if ptr_id in frag_depth_vars:
                keep_fp32.add(val_id)
            else:
                deps_of.setdefault(ptr_id, []).append(val_id)
        elif op in _IMAGE_COLOR_SAMPLE_OPS or op in _IMAGE_DREF_OPS or op == _OP_IMAGE_GATHER:
            if wc >= 5:
                ty, rid = words[at + 1], words[at + 2]
                res_type_of[rid] = ty
                op_of[rid] = op
                keep_fp32.add(words[at + 4])  # Coordinate
                for k in range(5, wc):
                    if op in _IMAGE_COLOR_SAMPLE_OPS and k == 5:
                        continue  # ImageOperands bitmask
                    if op in _IMAGE_DREF_OPS and k == 6:
                        continue  # ImageOperands bitmask
                    keep_fp32.add(words[at + k])
                if op in _IMAGE_DREF_OPS or op == _OP_IMAGE_GATHER:
                    keep_fp32.add(rid)
        elif op in _DERIV_OPS and wc >= 4:
            keep_fp32.add(words[at + 2])
            keep_fp32.add(words[at + 3])
        elif op in (_OP_CONVERT_F_TO_U, _OP_CONVERT_F_TO_S, _OP_BITCAST) and wc >= 4:
            keep_fp32.add(words[at + 2])
            keep_fp32.add(words[at + 3])
        elif op in (_OP_ACCESS_CHAIN, _OP_IN_BOUNDS_ACCESS_CHAIN) and wc >= 4:
            res_id, base_id = words[at + 2], words[at + 3]
            # Only keep non-function/non-output access chains (buffers/inputs) in FP32;
            # XenosRecomp uses OpAccessChain on local r0..r31 vec4 registers for .x/.y/.z/.w!
            if base_id in local_float_ptrs:
                local_float_ptrs.add(res_id)
                deps_of.setdefault(res_id, []).append(base_id)
                deps_of.setdefault(base_id, []).append(res_id)
            elif base_id in out_color_ptrs:
                out_color_ptrs.add(res_id)
                deps_of.setdefault(res_id, []).append(base_id)
                deps_of.setdefault(base_id, []).append(res_id)
            else:
                keep_fp32.add(res_id)
                keep_fp32.add(base_id)
            for k in range(4, wc):
                keep_fp32.add(words[at + k])
        elif op == _OP_LOAD and wc >= 4:
            ty, rid, ptr = words[at + 1], words[at + 2], words[at + 3]
            res_type_of[rid] = ty
            op_of[rid] = op
            deps_of.setdefault(rid, []).append(ptr)
            if ptr not in local_float_ptrs:
                keep_fp32.add(rid)
        elif op == _OP_EXT_INST and wc >= 5:
            ty, rid, ext_op = words[at + 1], words[at + 2], words[at + 4]
            res_type_of[rid] = ty
            op_of[rid] = op
            deps_of.setdefault(rid, []).extend(words[at + 5:at + wc])
            # Keep Pow/Exp/Log/Exp2/Log2/Sqrt/InverseSqrt/Length/Distance/Cross/Normalize + Modf/Frexp/InterpolateAt*
            # in FP32 to prevent FP16 (>65504) overflow on specular, fog, and world-space normal calculations!
            if ext_op in (26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 51, 66, 67, 68, 69, 73, 74, 75):
                keep_fp32.add(rid)
        elif op in _ARITH_PROMOTABLE_OPS and wc >= 4:
            ty, rid = words[at + 1], words[at + 2]
            res_type_of[rid] = ty
            op_of[rid] = op
            if op == _OP_VECTOR_SHUFFLE and wc >= 5:
                deps_of.setdefault(rid, []).extend([words[at + 3], words[at + 4]])
            elif op == _OP_COMPOSITE_EXTRACT and wc >= 4:
                deps_of.setdefault(rid, []).append(words[at + 3])
            elif op == _OP_COMPOSITE_INSERT and wc >= 5:
                deps_of.setdefault(rid, []).extend([words[at + 3], words[at + 4]])
            elif op == _OP_PHI:
                for k in range(3, wc, 2):
                    deps_of.setdefault(rid, []).append(words[at + k])
            else:
                deps_of.setdefault(rid, []).extend(words[at + 3:at + wc])
        at += wc

    if frag_depth_vars:
        return spv_bytes, 0

    all_f32 = float32_types | vec_float32_types
    stack = list(keep_fp32)
    while stack:
        cur = stack.pop()
        for dep in deps_of.get(cur, ()):
            if dep not in keep_fp32:
                keep_fp32.add(dep)
                stack.append(dep)

    to_decorate: list[int] = []
    color_samples_dec = 0
    if tier == 'full' and decorate_vars:
        for vid in sorted(func_float_vars):
            if vid not in keep_fp32 and vid not in already_relaxed:
                to_decorate.append(vid)
    for rid, ty in sorted(res_type_of.items()):
        if ty not in all_f32 or rid in keep_fp32 or rid in already_relaxed:
            continue
        op = op_of.get(rid, 0)
        if tier == 'tex_out':
            if op in _IMAGE_COLOR_SAMPLE_OPS:
                to_decorate.append(rid)
                color_samples_dec += 1
        else:
            if op in _ARITH_PROMOTABLE_OPS or op in _IMAGE_COLOR_SAMPLE_OPS or op == _OP_EXT_INST or op == _OP_LOAD:
                to_decorate.append(rid)
                if op in _IMAGE_COLOR_SAMPLE_OPS:
                    color_samples_dec += 1
    if tier == 'tex_out' and color_samples_dec == 0:
        return spv_bytes, 0
    if decorate_vars:
        for vid in sorted(output_color_vars):
            if vid not in keep_fp32 and vid not in already_relaxed:
                to_decorate.append(vid)

    if not to_decorate:
        return spv_bytes, 0

    dec_words: list[int] = []
    dec_hdr = (3 << 16) | _OP_DECORATE
    for tid in to_decorate:
        dec_words.extend((dec_hdr, tid, 0))
    out_words = words[:insert_pos] + dec_words + words[insert_pos:]
    return struct.pack(f'<{len(out_words)}I', *out_words), len(to_decorate)


def resolve_metal_tool(tool: str) -> list[str]:
    """Resolves direct Xcode Metal binary path once so we avoid 3300+ xcrun wrapper spawns."""
    r = subprocess.run(['xcrun', '-sdk', 'iphoneos', '-f', tool], capture_output=True, text=True)
    if r.returncode == 0:
        p = r.stdout.strip()
        if p and Path(p).is_file():
            return [p]
    return ['xcrun', '-sdk', 'iphoneos', tool]


def detect_spirv_opt_target_flags(spirv_opt_bin: str | None, sample_spv: Path | None,
                                  work_dir: Path, has_ssa: bool) -> list[str]:
    """Probes spirv-opt against a real game .spv so Vulkan 1.2/1.3 PhysicalStorageBuffer shaders pass."""
    if not spirv_opt_bin or not sample_spv or not sample_spv.is_file():
        return ['--target-env=vulkan1.3']
    probe_out = work_dir / '_spv_opt_probe.spv'
    pass_arg = '--ssa-rewrite' if has_ssa else '--eliminate-dead-code-aggressive'
    for cand in (['--target-env=vulkan1.3'], ['--target-env=vulkan1.2'], ['--skip-validation'], []):
        r = subprocess.run(
            [spirv_opt_bin, *cand, pass_arg, str(sample_spv), '-o', str(probe_out)],
            capture_output=True, text=True,
        )
        probe_out.unlink(missing_ok=True)
        if r.returncode == 0:
            print(f'[METAL][SPV-OPT] Selected target flags: {cand or ["default"]}', flush=True)
            return cand
    print('[METAL][SPV-OPT][WARN] All probe flags failed, falling back to --skip-validation', flush=True)
    return ['--skip-validation']


def detect_metal_toolchain_flags(work_dir: Path, spirv_cross: str, metal_bin: list[str], sample_spv: Path | None = None):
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
        [*metal_bin, '--version'],
        capture_output=True, text=True,
    ).stdout.strip()
    sc_help = subprocess.run([spirv_cross, '--help'], capture_output=True, text=True).stdout

    best_std = 'metal3.0'
    best_msl_ver = '30000'
    supports_invariant = False
    for std_flag, msl_num in (('metal3.2', '30200'), ('metal3.1', '30100'), ('metal3.0', '30000')):
        r = subprocess.run(
            [*metal_bin, f'-std={std_flag}', '-mios-version-min=18.0',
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
                [*metal_bin, f'-std={std_flag}', '-mios-version-min=18.0',
                 '-O2', '-c', str(probe_src), '-o', str(probe_air)],
                capture_output=True, text=True,
            )
            if r.returncode == 0:
                best_std = std_flag
                best_msl_ver = msl_num
                break

    opt_flag = '-O2'
    r_o3 = subprocess.run(
        [*metal_bin, f'-std={best_std}', '-mios-version-min=18.0',
         '-O3', '-c', str(probe_src), '-o', str(probe_air)],
        capture_output=True, text=True,
    )
    if r_o3.returncode == 0:
        opt_flag = '-O3'

    strict_math: list[str] = []
    r_nfm = subprocess.run(
        [*metal_bin, f'-std={best_std}', '-mios-version-min=18.0',
         opt_flag, '-fno-fast-math', '-c', str(probe_src), '-o', str(probe_air)],
        capture_output=True, text=True,
    )
    if r_nfm.returncode == 0:
        strict_math.append('-fno-fast-math')

    fast_math: list[str] = []
    r_fm = subprocess.run(
        [*metal_bin, f'-std={best_std}', '-mios-version-min=18.0',
         opt_flag, '-ffast-math', '-c', str(probe_src), '-o', str(probe_air)],
        capture_output=True, text=True,
    )
    if r_fm.returncode == 0:
        fast_math.append('-ffast-math')

    probe_src.unlink(missing_ok=True)
    probe_air.unlink(missing_ok=True)

    base_cmd = [
        *metal_bin,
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
        spv_path, work_dir, spirv_cross, spirv_opt_bin, run_spirv_opt_o,
        fp16_opt_flags, metal_cmd_strict, metal_cmd_fast, msl_ver, extra_sc_flags,
        supports_invariant, fast_math_ps_mode, fast_mask, fp16_ps_mode, overrides_dir,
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
                return None, None, f'spirv-cross failed: {res.stderr.strip()}', False, False, 'err', 0, 'err', ''
            try:
                msl_s, inf = normalize_entry_point_buffers(res.stdout, fn_name)
            except Exception as exc:
                return None, None, f'normalize failed: {exc}', False, False, 'err', 0, 'err', ''

        inv_applied = False
        if stage == 'vert' and supports_invariant:
            msl_s, inv_applied = inject_invariant_position(msl_s)

        use_fast = False
        fm_reason = 'vs' if stage == 'vert' else 'off'
        if allow_fast_math and stage == 'frag' and not override_used:
            use_fast, fm_reason = is_safe_fast_math_ps(msl_s, stem, fast_math_ps_mode, fast_mask)
        elif override_used and stage == 'frag' and '/* FAST_MATH */' in msl_s:
            use_fast, fm_reason = True, 'override'

        chosen_cmd = metal_cmd_fast if use_fast else metal_cmd_strict
        fp16_tier = 0  # 0=FP32, 2=Full UV-safe ALU FP16 (half4, keeping bindless texture2d<float> spec-compliant)
        fp16_diag = 'skip'
        fp16_err_sample = ''

        # v23.8: Compiler-grade SPIR-V RelaxedPrecision -> spirv-opt (--target-env=vulkan1.3) -> native MSL half4
        # Bindless spvDescriptorSet0 stays texture2d<float> (Metal requires float for R32Float/RGBA32Float).
        # Cascade: Tier-2a (spirv-opt --convert-relaxed-to-half) -> Tier-2b (direct spirv-cross RP) -> FP32
        if stage == 'frag' and not override_used and fp16_ps_mode != 'off' and not _FP16_FORBID_PAT.search(msl_s) and not _SCALAR_COLOR_OUT_PAT.search(msl_s):
            f4_c = msl_s.count('float4 ')
            smp_c = msl_s.count('.sample(') + msl_s.count('.read(')
            want_full = (
                (fp16_ps_mode == 'all')
                or (fp16_ps_mode == 'heavy' and f4_c >= 40 and smp_c >= 3)
                or (fp16_ps_mode == 'medium' and f4_c >= 16 and smp_c >= 1)
            )

            has_sroa, has_ssa, has_r2h, has_simp, has_dce, spv_opt_env = fp16_opt_flags
            if want_full and spirv_opt_bin and has_r2h:
                base_spv_for_fp16 = src_spv.read_bytes()
                if has_ssa:
                    ssa_spv = work_dir / f'{fn_name}_ssa.spv'
                    ssa_passes = (['--scalar-replacement=100'] if has_sroa else []) + ['--ssa-rewrite']
                    r_ssa = subprocess.run(
                        [spirv_opt_bin, *spv_opt_env, *ssa_passes, str(src_spv), '-o', str(ssa_spv)],
                        capture_output=True, text=True,
                    )
                    if (r_ssa.returncode != 0 or not ssa_spv.is_file()) and has_sroa:
                        r_ssa = subprocess.run(
                            [spirv_opt_bin, *spv_opt_env, '--ssa-rewrite', str(src_spv), '-o', str(ssa_spv)],
                            capture_output=True, text=True,
                        )
                    if r_ssa.returncode == 0 and ssa_spv.is_file():
                        base_spv_for_fp16 = ssa_spv.read_bytes()
                    else:
                        fp16_diag = 'ssa_fail'
                        fp16_err_sample = (r_ssa.stderr or '').strip()[:160]
                    ssa_spv.unlink(missing_ok=True)

                dec_spv_b, dec_n = inject_spirv_relaxed_precision(base_spv_for_fp16, tier='full', decorate_vars=False)
                if dec_n < 4:
                    if fp16_diag == 'skip':
                        fp16_diag = f'dec_low({dec_n})'
                else:
                    tmp_spv = work_dir / f'{fn_name}_full.spv'
                    f16_spv = work_dir / f'{fn_name}_full_f16.spv'
                    tmp_spv.write_bytes(dec_spv_b)
                    opt_cmd = [spirv_opt_bin, *spv_opt_env, '--convert-relaxed-to-half']
                    if has_simp:
                        opt_cmd.append('--simplify-instructions')
                    if has_dce:
                        opt_cmd.append('--eliminate-dead-code-aggressive')
                    opt_cmd.extend([str(tmp_spv), '-o', str(f16_spv)])
                    r_f16 = subprocess.run(opt_cmd, capture_output=True, text=True)
                    if r_f16.returncode != 0 or not f16_spv.is_file():
                        r_f16 = subprocess.run(
                            [spirv_opt_bin, '--skip-validation', '--convert-relaxed-to-half', str(tmp_spv), '-o', str(f16_spv)],
                            capture_output=True, text=True,
                        )
                    tmp_spv.unlink(missing_ok=True)
                    def _try_sc_and_metal_fp16(spv_file: Path, tag_ok: str):
                        nonlocal fp16_diag, fp16_err_sample
                        sc_cmd = [
                            spirv_cross, str(spv_file), '--msl', '--msl-version', msl_ver, '--msl-ios',
                            '--msl-argument-buffers', '--msl-argument-buffer-tier', '2',
                            '--msl-device-argument-buffer', '0', '--msl-device-argument-buffer', '1',
                            '--msl-device-argument-buffer', '2', '--msl-device-argument-buffer', '3',
                            '--msl-force-active-argument-buffer-resources', '--msl-decoration-binding',
                            *extra_sc_flags, '--rename-entry-point', 'main', fn_name, stage,
                        ]
                        sc_r = subprocess.run(sc_cmd, capture_output=True, text=True)
                        if sc_r.returncode != 0 and extra_sc_flags:
                            sc_r = subprocess.run([c for c in sc_cmd if c not in extra_sc_flags], capture_output=True, text=True)
                        if sc_r.returncode != 0:
                            fp16_diag = 'sc_fail'
                            fp16_err_sample = (sc_r.stderr or '').strip()[:160]
                            return None
                        try:
                            msl_rp, inf_rp = normalize_entry_point_buffers(sc_r.stdout, fn_name)
                        except Exception:
                            msl_rp, inf_rp = '', None
                        half_hits = (
                            msl_rp.count('half4 ') + msl_rp.count('half3 ')
                            + msl_rp.count('half2 ') + msl_rp.count('half ')
                        )
                        if half_hits < 4 or inf_rp is None:
                            fp16_diag = f'half_low({half_hits})'
                            return None
                        msl_path.write_text(msl_rp, encoding='utf-8')
                        mr = subprocess.run([*chosen_cmd, '-c', str(msl_path), '-o', str(air_path)], capture_output=True, text=True)
                        if mr.returncode == 0:
                            return (msl_rp, inf_rp, None, inv_applied, use_fast, fm_reason, 2, tag_ok, '')
                        fp16_diag = 'metal_fail'
                        fp16_err_sample = (mr.stderr or '').strip()[:160]
                        return None

                    if r_f16.returncode == 0 and f16_spv.is_file():
                        res_t2a = _try_sc_and_metal_fp16(f16_spv, 'ok_r2h')
                        f16_spv.unlink(missing_ok=True)
                        if res_t2a is not None:
                            return res_t2a
                    else:
                        fp16_diag = 'r2h_fail'
                        fp16_err_sample = (r_f16.stderr or '').strip()[:160]
                        f16_spv.unlink(missing_ok=True)

                    # Tier-2b fallback: direct spirv-cross RelaxedPrecision -> MSL half4 (bypasses spirv-opt)
                    direct_spv = work_dir / f'{fn_name}_direct_rp.spv'
                    direct_spv.write_bytes(dec_spv_b)
                    res_t2b = _try_sc_and_metal_fp16(direct_spv, 'ok_direct_rp')
                    direct_spv.unlink(missing_ok=True)
                    if res_t2b is not None:
                        return res_t2b

            # No Tier-1 texture2d<half> rewrite: bindless heap carries R32Float/RG32Float/RGBA32Float textures.

        msl_path.write_text(msl_s, encoding='utf-8')
        mres = subprocess.run(
            [*chosen_cmd, '-c', str(msl_path), '-o', str(air_path)],
            capture_output=True,
            text=True,
        )
        if mres.returncode != 0 and inv_applied:
            msl_s = msl_s.replace('[[position, invariant]]', '[[position]]')
            inv_applied = False
            msl_path.write_text(msl_s, encoding='utf-8')
            mres = subprocess.run(
                [*chosen_cmd, '-c', str(msl_path), '-o', str(air_path)],
                capture_output=True,
                text=True,
            )
        if mres.returncode != 0:
            return None, inf, f'metal compile failed: {mres.stderr.strip()}', inv_applied, use_fast, fm_reason, 0, fp16_diag, fp16_err_sample
        return msl_s, inf, None, inv_applied, use_fast, fm_reason, fp16_tier, fp16_diag, fp16_err_sample

    spv_optimized = False
    msl_src = info = err_msg = None
    inv_applied = used_fast = False
    fm_reason = ''
    fp16_tier = 0
    fp16_diag = 'skip'
    fp16_err_sample = ''
    if run_spirv_opt_o and spirv_opt_bin and stage == 'frag' and not override_used:
        opt_spv = work_dir / f'{fn_name}.opt.spv'
        spv_opt_env = fp16_opt_flags[5]
        r_opt = subprocess.run(
            [spirv_opt_bin, *spv_opt_env, '-O', str(spv_path), '-o', str(opt_spv)],
            capture_output=True, text=True,
        )
        if r_opt.returncode == 0 and opt_spv.is_file():
            msl_src, info, err_msg, inv_applied, used_fast, fm_reason, fp16_tier, fp16_diag, fp16_err_sample = translate_and_compile(opt_spv, allow_fast_math=True)
            if err_msg is None:
                spv_optimized = True
        opt_spv.unlink(missing_ok=True)

    if not spv_optimized:
        msl_src, info, err_msg, inv_applied, used_fast, fm_reason, fp16_tier, fp16_diag, fp16_err_sample = translate_and_compile(spv_path, allow_fast_math=True)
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
    h4_cnt = (msl_src.count('half4 ') + msl_src.count('half3 ') + msl_src.count('half2 ')) if stage == 'frag' else 0
    return (
        stem, stage, str(air_path), None,
        {
            'info': info, 'sig': sig_line, 'structs': set_structs,
            'opt': spv_optimized, 'inv': inv_applied, 'fast': used_fast, 'ovr': override_used,
            'fp16': fp16_tier, 'fm_reason': fm_reason, 'fp16_diag': fp16_diag, 'fp16_err': fp16_err_sample, 'samples': samples_cnt, 'disc': has_disc, 'f4': f4_cnt, 'h4': h4_cnt,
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


def pack_metalar(air_files: list[str], ar_path: Path, metal_ar_bin: list[str]):
    """Packs all .air files into a .metalar in a SINGLE O(N) metal-ar invocation (fixes O(N^2) 20min bottleneck)."""
    t0 = time.monotonic()
    if ar_path.exists():
        ar_path.unlink()
    if not air_files:
        return
    ar_abs = ar_path.resolve()
    common_dir = Path(air_files[0]).resolve().parent
    all_same_dir = all(Path(f).resolve().parent == common_dir for f in air_files)
    names = [Path(f).name for f in air_files] if all_same_dir else air_files
    run_cwd = str(common_dir) if all_same_dir else None
    total_arg_bytes = sum(len(x) + 1 for x in names)
    if total_arg_bytes < 200_000:
        subprocess.run([*metal_ar_bin, 'rcs', str(ar_abs), *names], cwd=run_cwd, check=True)
    else:
        chunk_size = 1000
        for idx in range(0, len(names), chunk_size):
            subprocess.run(
                [*metal_ar_bin, 'rcs', str(ar_abs), *names[idx:idx + chunk_size]],
                cwd=run_cwd,
                check=True,
            )
    print(f'[METAL][TIME] pack_metalar ({len(air_files)} .air, single_shot={int(total_arg_bytes < 200_000)}): {time.monotonic() - t0:.1f}s', flush=True)


def link_metallib_from_archive(game_ar: Path, passes_air: Path, work_dir: Path, out_lib: Path,
                               metallib_bin: list[str], metal_ar_bin: list[str]):
    """Links precompiled game_shaders.metalar + freshly compiled naruto_passes.air into out_lib."""
    t0 = time.monotonic()
    out_lib.parent.mkdir(parents=True, exist_ok=True)
    rc = subprocess.run(
        [*metallib_bin, str(game_ar), str(passes_air), '-o', str(out_lib)],
        capture_output=True, text=True,
    ).returncode
    if rc != 0:
        merged_ar = work_dir / 'naruto_merged.metalar'
        shutil.copy2(game_ar, merged_ar)
        subprocess.run([*metal_ar_bin, 'rcs', str(merged_ar), str(passes_air)], check=True)
        subprocess.run([*metallib_bin, str(merged_ar), '-o', str(out_lib)], check=True)
    print(f'[METAL][TIME] metallib link: {time.monotonic() - t0:.1f}s', flush=True)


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
    parser.add_argument('--fast-math-ps', choices=('safe', 'strict', 'off', 'all'), default='safe',
                        help='Per-shader -ffast-math for fragment shaders: safe (all non-depth color PS), strict, off, all')
    parser.add_argument('--fp16-ps', choices=('heavy', 'medium', 'all', 'off'), default='medium',
                        help='UV-safe FP16 promotion for color fragment shaders (default: medium)')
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
    spirv_opt_bin = None
    if args.spirv_opt and args.spirv_opt.is_file():
        spirv_opt_bin = str(args.spirv_opt)
    elif shutil.which('spirv-opt'):
        spirv_opt_bin = shutil.which('spirv-opt')
    run_spirv_opt_o = bool(args.enable_spirv_opt and spirv_opt_bin)
    spv_opt_ver = 'none'
    has_sroa = False
    has_ssa = False
    has_r2h = False
    has_simp = False
    has_dce = False
    if spirv_opt_bin:
        spv_opt_ver = subprocess.run([spirv_opt_bin, '--version'], capture_output=True, text=True).stdout.strip()
        opt_help = subprocess.run([spirv_opt_bin, '--help'], capture_output=True, text=True).stdout
        has_sroa = '--scalar-replacement' in opt_help
        has_ssa = '--ssa-rewrite' in opt_help
        has_r2h = '--convert-relaxed-to-half' in opt_help
        has_simp = '--simplify-instructions' in opt_help
        has_dce = '--eliminate-dead-code-aggressive' in opt_help

    metal_bin = resolve_metal_tool('metal')
    metal_ar_bin = resolve_metal_tool('metal-ar')
    metallib_bin = resolve_metal_tool('metallib')

    spv_files = sorted(args.spv_dir.glob('*.spv')) if args.spv_dir.is_dir() else []
    sample_spv = spv_files[0] if spv_files else None
    spv_opt_env = detect_spirv_opt_target_flags(spirv_opt_bin, sample_spv, args.work, has_ssa)
    fp16_opt_flags = (has_sroa, has_ssa, has_r2h, has_simp, has_dce, spv_opt_env)
    fast_mask = os.environ.get('NARUTO_FAST_MASK', '').strip()
    overrides_dir = args.overrides_dir if (args.overrides_dir and args.overrides_dir.is_dir()) else None
    print(
        f'[METAL] v23.8 FINAL A19-MAX-CPU+GPU spirv-cross: {spirv_cross} ({sc_ver}) | spirv-opt: {spirv_opt_bin or "NONE"} '
        f'(optO={int(run_spirv_opt_o)}, sroa={int(has_sroa)}, ssa={int(has_ssa)}, r2h={int(has_r2h)}, simp={int(has_simp)}, dce={int(has_dce)}, env={spv_opt_env}) '
        f'| fast_math_ps={args.fast_math_ps} fp16_ps={args.fp16_ps} mask={fast_mask or "none"} overrides={overrides_dir or "none"}',
        flush=True,
    )

    (
        metal_cmd_strict, metal_cmd_fast, msl_ver, extra_sc_flags, metal_ver, supports_invariant,
    ) = detect_metal_toolchain_flags(args.work, spirv_cross, metal_bin, sample_spv)

    script_bytes = Path(__file__).read_bytes()
    passes_bytes = args.passes_metal.read_bytes()

    h_tc = hashlib.sha256()
    h_tc.update(b'v23_8_a19_final_fm_fp16_no_t1_half_tex_vk13_fastar')
    h_tc.update(f'optO={int(run_spirv_opt_o)}|ssa={int(has_ssa)}|r2h={int(has_r2h)}|simp={int(has_simp)}|dce={int(has_dce)}'.encode())
    h_tc.update(script_bytes)
    h_tc.update(metal_ver.encode())
    h_tc.update(sc_ver.encode())
    h_tc.update(spv_opt_ver.encode())
    h_tc.update(' '.join(metal_cmd_strict).encode())
    h_tc.update(' '.join(metal_cmd_fast).encode())
    h_tc.update(msl_ver.encode())
    h_tc.update(' '.join(extra_sc_flags).encode())
    h_tc.update(f'inv={int(supports_invariant)}|fm={args.fast_math_ps}|fp16={args.fp16_ps}|mask={fast_mask}'.encode())
    if overrides_dir:
        for ov in sorted(overrides_dir.glob('*.metal')):
            h_tc.update(ov.name.encode())
            h_tc.update(ov.read_bytes())
    tc_sig = h_tc.hexdigest()[:16]

    passes_sig = hashlib.sha256(passes_bytes + tc_sig.encode()).hexdigest()[:16]
    game_ar_cache = (args.store / f'game_shaders-{tc_sig}.metalar') if args.store else None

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
            link_metallib_from_archive(game_ar_cache, passes_air, args.work, args.out, metallib_bin, metal_ar_bin)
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

    passes_air = args.work / 'naruto_passes.air'
    subprocess.run([*metal_cmd_fast, '-c', str(args.passes_metal), '-o', str(passes_air)], check=True)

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
                str(p), str(args.work), spirv_cross, spirv_opt_bin, run_spirv_opt_o,
                fp16_opt_flags, metal_cmd_strict, metal_cmd_fast, msl_ver, extra_sc_flags,
                supports_invariant, args.fast_math_ps, fast_mask, args.fp16_ps,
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
        fp16_full_hits = 0
        fp16_tex_hits = 0
        ovr_hits = 0
        vs_count = 0
        ps_count = 0
        vs_samples = []
        ps_samples = []
        heavy_ps = []
        fm_reasons = Counter()
        fp16_diags = Counter()
        fp16_err_samples: list[str] = []
        t_compile_start = time.monotonic()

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
                            tot_v4 = meta.get('f4', 0) + meta.get('h4', 0)
                            score = meta.get('samples', 0) * 10 + (25 if meta.get('disc') else 0) + tot_v4
                            heavy_ps.append((
                                score, stem, meta.get('samples', 0), meta.get('disc', False),
                                meta.get('f4', 0), meta.get('h4', 0), meta.get('fast', False), meta.get('fp16', 0),
                            ))
                    if meta:
                        if meta.get('opt'):
                            opt_hits += 1
                        if meta.get('inv'):
                            inv_hits += 1
                        if meta.get('fast'):
                            fast_hits += 1
                        if stage == 'frag':
                            fm_reasons[meta.get('fm_reason', 'unk')] += 1
                            fp16_diags[meta.get('fp16_diag', 'skip')] += 1
                            fe = meta.get('fp16_err', '')
                            if fe and len(fp16_err_samples) < 3 and fe not in fp16_err_samples:
                                fp16_err_samples.append(f'{stem}: {fe}')
                        if meta.get('fp16') == 2:
                            fp16_full_hits += 1
                        elif meta.get('fp16') == 1:
                            fp16_tex_hits += 1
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
            f'[METAL][V23.8] Compiled {game_count} shaders in {time.monotonic() - t_compile_start:.1f}s '
            f'(VS={vs_count} invariant={inv_hits}, '
            f'PS={ps_count} fastMath={fast_hits} strict={ps_count - fast_hits}, '
            f'fp16Full={fp16_full_hits} fp16Tex={fp16_tex_hits}, '
            f'spirvOpt={opt_hits}, overrides={ovr_hits})',
            flush=True,
        )
        print(f'[METAL][DIAG] fastMath_reasons={dict(fm_reasons)} | fp16_diag={dict(fp16_diags)}', flush=True)
        for es in fp16_err_samples:
            print(f'[METAL][FP16_SAMPLE_ERR] {es}', flush=True)
        if heavy_ps:
            heavy_ps.sort(reverse=True)
            print('[METAL][HEAVY_PS] Top 12 heaviest fragment shaders:', flush=True)
            for sc, st, smp, dsc, f4, h4, fm, fp in heavy_ps[:12]:
                print(f'  score={sc:3d} {st} samples={smp} discard={int(dsc)} float4={f4} half4={h4} fast={int(fm)} fp16Tier={fp}', flush=True)
        pack_metalar(sorted(game_airs), game_ar_work, metal_ar_bin)
        if game_ar_cache:
            game_ar_cache.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(game_ar_work, game_ar_cache)
            if game_ar_sig_file:
                game_ar_sig_file.write_text(game_sig)

    link_metallib_from_archive(game_ar_work, passes_air, args.work, args.out, metallib_bin, metal_ar_bin)
    label = f'{game_count} game + 1 pass' if game_count >= 0 else 'cached game + fresh pass'
    print(f'[METAL][OK] Built {args.out} ({label}, {args.out.stat().st_size / 1024:.1f} KB)', flush=True)

    if args.store:
        args.store.mkdir(parents=True, exist_ok=True)
        if cached:
            shutil.copy2(args.out, cached)
        shutil.copy2(args.out, args.store / f'NarutoShaders-{tc_sig}-{passes_sig}.metallib')


if __name__ == '__main__':
    main()
