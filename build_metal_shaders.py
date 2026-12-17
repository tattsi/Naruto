#!/usr/bin/env python3
"""Offline SPIR-V -> MSL 3.2/3.0 -> iOS Apple A19 .metallib compiler for Naruto: Rise of a Ninja (v25.11 IDEAL-720P: FP32-SHADOW-V2+NAN-SAFE-SFU+FULL-EARLY-DISCARD+BIT-EXACT-VS+HALF4-REGS+PSC-CSE+26OVR)."""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor, as_completed
import hashlib
import os
from pathlib import Path
import re
import resource
import shutil
import struct
import subprocess
import time
import zipfile


KONOHA_KNOWN_PS = (
    'ps-00303895', 'ps-002FB46D', 'ps-00301499', 'ps-002DCFAD',
    'ps-002C5939', 'ps-002C5601', 'ps-002C5E01', 'ps-002C5899',
)


def parse_dump_spec(spec: str) -> tuple[int, set[str]]:
    """Parses --dump-shaders spec: 'top20', 'konoha', or comma-separated names like 'ps-00303895,ps-002FB46D'."""
    top_n = 0
    wanted: set[str] = set()
    for raw in re.split(r'[\s,;]+', (spec or '').strip()):
        tok = raw.strip()
        if not tok:
            continue
        low = tok.lower()
        m_top = re.fullmatch(r'top(\d+)', low)
        if m_top:
            top_n = max(top_n, int(m_top.group(1)))
        elif low in ('all', 'all_ps', 'allps'):
            top_n = max(top_n, 100000)
        elif low == 'konoha':
            top_n = max(top_n, 15)
            for k in KONOHA_KNOWN_PS:
                wanted.add(k.lower())
        else:
            # Strip optional "+specN" or ".metal" / "msl_" prefix so user can paste straight from SHADER_AUDIT
            base = tok.split('+', 1)[0]
            if base.lower().endswith('.metal'):
                base = base[:-6]
            if base.lower().endswith('_ez'):
                base = base[:-3]
            if base.lower().startswith('msl_'):
                base = base[4:]
            wanted.add(base.lower().replace('_', '-'))
            wanted.add(base.lower())
    return top_n, wanted


def stem_matches_wanted(stem: str, fn_name: str, wanted: set[str]) -> bool:
    if not wanted:
        return False
    sl = stem.lower()
    fl = fn_name.lower()
    return (
        sl in wanted
        or sl.replace('_', '-') in wanted
        or fl in wanted
        or (fl[4:] if fl.startswith('msl_') else fl) in wanted
    )


def save_spv_backup(spv_files: list[Path], store_dir: Path | None):
    if not store_dir or not spv_files:
        return
    store_dir.mkdir(parents=True, exist_ok=True)
    bp = store_dir / 'spv_backup.zip'
    if bp.is_file() and bp.stat().st_size > 100000:
        return
    tmp = store_dir / 'spv_backup.zip.tmp'
    with zipfile.ZipFile(tmp, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for p in spv_files:
            zf.write(p, arcname=p.name)
    shutil.move(str(tmp), str(bp))
    print(f'[METAL][DUMP] Saved SPIR-V backup ({len(spv_files)} shaders, {bp.stat().st_size / 1024 / 1024:.1f} MB) -> {bp.name}', flush=True)


def extract_spv_from_backup(store_dir: Path | None, work_dir: Path, wanted: set[str], need_all: bool) -> list[Path]:
    if not store_dir:
        return []
    bp = store_dir / 'spv_backup.zip'
    if not bp.is_file():
        return []
    out_dir = work_dir / '_spv_extracted'
    out_dir.mkdir(parents=True, exist_ok=True)
    extracted: list[Path] = []
    with zipfile.ZipFile(bp, 'r') as zf:
        for info in zf.infolist():
            if not info.filename.endswith('.spv'):
                continue
            stem = Path(info.filename).stem
            fn_name = sanitize_fn_name(stem)
            if need_all or stem_matches_wanted(stem, fn_name, wanted):
                target = out_dir / Path(info.filename).name
                target.write_bytes(zf.read(info.filename))
                extracted.append(target)
    return sorted(extracted)


def write_dumped_shaders(dump_dir: Path, records: list[dict], top_n: int, wanted: set[str]):
    dump_dir.mkdir(parents=True, exist_ok=True)
    selected: list[dict] = []
    seen_stems: set[str] = set()
    for rec in records:
        if stem_matches_wanted(rec['stem'], rec['fn_name'], wanted):
            if rec['stem'] not in seen_stems:
                seen_stems.add(rec['stem'])
                selected.append(rec)
    if top_n > 0:
        ps_recs = [r for r in records if r['stage'] == 'frag']
        ps_recs.sort(key=lambda r: r['score'], reverse=True)
        for rec in ps_recs[:top_n]:
            if rec['stem'] not in seen_stems:
                seen_stems.add(rec['stem'])
                selected.append(rec)

    manifest_lines = [
        '# Dumped Metal shaders for manual optimization (place tuned files in shader_overrides/<fn_name>.metal)',
        f'# Selected: {len(selected)} shader(s)',
    ]
    written = 0
    for rec in selected:
        fn = rec['fn_name']
        (dump_dir / f'{fn}.metal').write_text(rec['msl_src'], encoding='utf-8')
        written += 1
        if rec.get('ez_msl'):
            (dump_dir / f'{fn}_ez.metal').write_text(rec['ez_msl'], encoding='utf-8')
            written += 1
        if rec.get('msl_orig') and rec['msl_orig'] != rec['msl_src']:
            (dump_dir / f'{fn}_fp32_ref.metal').write_text(rec['msl_orig'], encoding='utf-8')
            written += 1
        manifest_lines.append(
            f"{rec['stem']} ({fn}) stage={rec['stage']} score={rec['score']} "
            f"samples={rec['samples']} disc={int(rec['disc'])} f4={rec['f4']} h4={rec['h4']} "
            f"fast={int(rec['fast'])} fp16={rec['fp16']} ez={int(bool(rec.get('ez_msl')))}"
        )
    (dump_dir / 'MANIFEST.txt').write_text('\n'.join(manifest_lines) + '\n', encoding='utf-8')
    print(f'[METAL][DUMP] Exported {len(selected)} shader(s) ({written} .metal files) -> {dump_dir}', flush=True)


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


_EARLY_Z_FORBID_PAT = re.compile(
    r'discard_fragment|\[\[depth\(|\[\[stencil\]\]|\[\[sample_mask\]\]|\[\[early_fragment_tests\]\]|\.write\s*\(|\batomic_'
)


def inject_early_fragment_tests(msl: str, fn_name: str) -> tuple[str, bool]:
    """Marks opaque fragment shaders (no discard/depth-write/UAV writes) with [[early_fragment_tests]]
    so Apple A19 TBDR skips fragment shading on occluded pixels before launching shader warps."""
    if _EARLY_Z_FORBID_PAT.search(msl):
        return msl, False
    pat = re.compile(
        rf'(^[ \t]*)(fragment\s+[A-Za-z0-9_<>:*\s]+?\b{re.escape(fn_name)}\s*\()',
        re.MULTILINE,
    )
    updated, n = pat.subn(r'\1[[early_fragment_tests]]\n\1\2', msl, count=1)
    return updated, (n > 0)


_RO_PTR_WRITE_FORBID_PAT = re.compile(
    r'\.write\s*\(|\batomic_|->[A-Za-z_]\w*(?:\[[^\]]+\])?\s*=(?!=)'
)
# v25.1 FIX: ONLY promote read-only PhysicalStorageBuffer constant loads (`reinterpret_cast<const device ...*>`
# and concrete scalar/vector pointer declarations like `const device uint* _68 = reinterpret_cast<...>`).
# NEVER touch `spvDescriptorArray<T>` (`const device spvDescriptor<T>*`, `const device void*`, `const device T*`),
# whose `operator[]` returns `const device T&` from `spvDescriptorSetBuffer0`!
_RO_CAST_DEVICE_PAT = re.compile(
    r'reinterpret_cast<\s*(?:const\s+)?device\s+(?:const\s+)?((?:(?:unsigned|signed|short|long)\s+)?[A-Za-z_]\w*\s*(?:const\s+)?\*)\s*>'
)
_RO_VAR_DEVICE_PAT = re.compile(
    r'^([ \t]*)(?:const\s+)?device\s+(?:const\s+)?((?:(?:unsigned|signed|short|long)\s+)?(?:float|half|uint|int|ulong|long|uchar|char|ushort|short)[234]?\s*\*\s*[A-Za-z_]\w*\s*=\s*reinterpret_cast<\s*const\s+constant\b)',
    re.MULTILINE,
)


def _compute_push_struct_size(body: str) -> int | None:
    """Computes exact byte size of SPIRV-Cross PushConstants struct; returns None if non-standard."""
    cur = 0
    max_align = 1
    for raw in body.split(';'):
        stmt = re.sub(r'//[^\n]*', '', raw).strip()
        if not stmt:
            continue
        m_pad = re.fullmatch(r'(?:unsigned\s+)?(?:char|uchar|int8_t|uint8_t)\s+[A-Za-z_]\w*\s*\[\s*(\d+)\s*\]', stmt)
        if m_pad:
            cur += int(m_pad.group(1))
            continue
        if '*' in stmt or re.match(r'^(?:uint64_t|int64_t|ulong|long|uint2|int2|float2)\b', stmt):
            align, sz = 8, 8
        elif re.match(r'^(?:uint|int|float|uint32_t|int32_t)\b', stmt):
            align, sz = 4, 4
        else:
            return None
        max_align = max(max_align, align)
        cur = (cur + align - 1) & ~(align - 1)
        cur += sz
    if cur == 0 or max_align > 8:
        return None
    final_sz = (cur + max_align - 1) & ~(max_align - 1)
    return final_sz


def inject_vs_instancing(msl: str, fn_name: str) -> tuple[str, str, bool]:
    """v25.0 Hardware Instancing transform for Vertex Shaders:
    Pads PushConstants struct to exact 24 bytes (verified by static_assert), indexes buffer(4)
    by [[instance_id]], and renames entry point `msl_vs_XXXX` -> `msl_vs_XXXX_i`.
    Works identically for instanceCount==1 and instanceCount==N (N<=64)."""
    if 'instance_id' in msl or 'function_constant(' in msl:
        return msl, fn_name, False
    sig_pat = re.compile(
        rf'(vertex\s+[A-Za-z0-9_<>:*\s]+?\b){re.escape(fn_name)}(\s*\()([\s\S]*?)(\)\s*\{{)',
        re.MULTILINE,
    )
    ms = sig_pat.search(msl)
    if not ms:
        return msl, fn_name, False
    params = ms.group(3)
    pc_pat = re.compile(r'constant\s+([A-Za-z_]\w*)\s*&\s*([A-Za-z_]\w*)\s*\[\[buffer\(4\)\]\]')
    mp = pc_pat.search(params)
    if not mp:
        return msl, fn_name, False
    pc_type, pc_var = mp.group(1), mp.group(2)

    st_pat = re.compile(rf'(struct\s+{re.escape(pc_type)}\s*\{{)([\s\S]*?)(\}};)', re.MULTILINE)
    mst = st_pat.search(msl)
    if not mst:
        return msl, fn_name, False
    sz = _compute_push_struct_size(mst.group(2))
    if sz not in (8, 16, 24):
        return msl, fn_name, False

    pad_fields = ''
    if sz == 8:
        pad_fields = '    uint64_t _naruto_pc_pad1;\n    uint64_t _naruto_pc_pad2;\n'
    elif sz == 16:
        pad_fields = '    uint64_t _naruto_pc_pad2;\n'

    inst_fn = fn_name + '_i'
    new_params = (
        params[:mp.start()]
        + f'constant {pc_type}* _naruto_pc_arr [[buffer(4)]], uint _naruto_iid [[instance_id]]'
        + params[mp.end():]
    )
    inst_msl = (
        msl[:ms.start()]
        + ms.group(1) + inst_fn + ms.group(2) + new_params + ms.group(4)
        + f'\n    constant {pc_type}& {pc_var} = _naruto_pc_arr[_naruto_iid];'
        + msl[ms.end():]
    )
    mst2 = st_pat.search(inst_msl)
    if not mst2:
        return msl, fn_name, False
    inst_msl = (
        inst_msl[:mst2.start()]
        + mst2.group(1) + mst2.group(2) + pad_fields + mst2.group(3)
        + f'\nstatic_assert(sizeof({pc_type}) == 24, "naruto_pc24");'
        + inst_msl[mst2.end():]
    )
    return inst_msl, inst_fn, True


def promote_ro_device_to_constant(msl: str) -> tuple[str, bool]:
    """v25.1 A19 Uniform ALU & Constant Cache optimization (spvDescriptorArray-safe!):
    Promotes ONLY read-only PhysicalStorageBuffer constant loads (`reinterpret_cast<const device T*>`
    and their local pointer variables) to `const constant T*`, leaving `spvDescriptorArray` and
    `const device spvDescriptorSetBufferN&` 100% untouched so every batch compiles on the first try."""
    if _RO_PTR_WRITE_FORBID_PAT.search(msl):
        return msl, False
    updated, n1 = _RO_CAST_DEVICE_PAT.subn(r'reinterpret_cast<const constant \1>', msl)
    updated, n2 = _RO_VAR_DEVICE_PAT.subn(r'\1const constant \2', updated)
    return updated, ((n1 + n2) > 0)


_SPEC_AT_DECL_PAT = re.compile(
    r'^[ \t]*constant\s+uint\s+(_\d+)\s*=\s*\(\s*g_SpecConstants\s*&\s*2u\s*\)\s*;\s*$',
    re.MULTILINE,
)
_SPEC_A2C_DECL_PAT = re.compile(
    r'^[ \t]*constant\s+uint\s+(_\d+)\s*=\s*\(\s*g_SpecConstants\s*&\s*8u\s*\)\s*;\s*$',
    re.MULTILINE,
)
_SPEC_TMP_DECL_PAT = re.compile(
    r'^[ \t]*constant\s+uint\s+g_SpecConstants_tmp\s*\[\[function_constant\(0\)\]\]\s*;\s*\n?',
    re.MULTILINE,
)
_SPEC_VAL_DECL_PAT = re.compile(
    r'^[ \t]*constant\s+uint\s+g_SpecConstants\s*=\s*is_function_constant_defined\(g_SpecConstants_tmp\)\s*\?\s*g_SpecConstants_tmp\s*:\s*0u\s*;\s*\n?',
    re.MULTILINE,
)
_SPEC_TAIL_BLOCK_PAT = re.compile(
    r'\n[ \t]*if\s*\(\s*(_\d+)\s*!=\s*0u\s*\)\s*\{[^{}]*\{[^{}]*discard_fragment\(\);[^{}]*\}[^{}]*\}\s*else\s*\{\s*if\s*\(\s*(_\d+)\s*!=\s*0u\s*\)\s*\{[^{}]*\}\s*\}',
    re.DOTALL,
)
_CLAMP_HALF_INF_PAT = re.compile(
    r'half\(-3\.4028234663852885981170418348452e\+38\)\s*,\s*half\(3\.4028234663852885981170418348452e\+38\)'
)
_MAX_SELF_PAT = re.compile(
    r'\b(?:precise::)?max\(((?:half[234]?\([_A-Za-z0-9_.]+\)(?:\.[xyzw]{1,4})?|[_A-Za-z][A-Za-z0-9_.]*))\s*,\s*\1\)'
)
_OUT_COLOR0_F4_PAT = re.compile(r'^([ \t]*)float4(\s+out_var_SV_Target0\s*\[\[color\(0\)\]\]\s*;)', re.MULTILINE)
_OUT_COLOR0_ASSIGN_PAT = re.compile(r'^([ \t]*out\.out_var_SV_Target0\s*=\s*)(?!half4\()([^;\n]+);', re.MULTILINE)

_GETW_A2C_BLOCK_PAT = re.compile(
    r'^[ \t]*uint2\s+(_\d+)\s*=\s*uint2\((g_Texture2DDescriptorHeap\[[^\]]+\])\.get_width\(\),\s*\2\.get_height\(\)\);\n'
    r'[ \t]*uint2\s+(_\d+);\n'
    r'[ \t]*\3\.x\s*=\s*\1\.x;\n'
    r'[ \t]*\3\.y\s*=\s*\1\.y;\n'
    r'[ \t]*float2\s+(_\d+)\s*=\s*float2\(\3\)\s*\*\s*((?:in\.in_var_[A-Za-z0-9_]+|_\d+)\.[xyzw]{2});\n',
    re.MULTILINE,
)
_BARE_F4_SAMPLE_PAT = re.compile(
    r'^([ \t]*float4\s+_\d+\s*=\s*)(g_Texture(?:2D|Cube)DescriptorHeap\[[^\]]+\]\.sample\([^;\n]+\));$',
    re.MULTILINE,
)
_SAMPLE_CALL_CHECK_PAT = re.compile(r'g_Texture(?:2D|Cube)DescriptorHeap\[[^\]]+\]\.sample\(')
_PSC_F4_LOAD_PAT = re.compile(
    r'^(    )float4 (_\d+) = \*\(reinterpret_cast<const constant float4\*>\(g_PushConstants\.PixelShaderConstants(?:\s*\+\s*(\d+)ul)?\)\);$'
)
_PSC_PTR0_PAT = re.compile(
    r'^(    )const constant float4\* (_\d+) = reinterpret_cast<const constant float4\*>\(g_PushConstants\.PixelShaderConstants\);$',
    re.MULTILINE,
)
_RO_F4_LIT_VEC_PAT = re.compile(
    r'^    float4 (_\d+) = float4\((-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?)\);$',
    re.MULTILINE,
)
_F4_WRAP_SAMPLE_PAT = re.compile(
    r'^    float4 (_\d+) = float4\((g_Texture(?:2D|Cube)DescriptorHeap\[[^\]]+\]\.sample\([^;\n]+\))\);$',
    re.MULTILINE,
)
_FP16_RSQRT_PAT = re.compile(r'half\(rsqrt\(float\(abs\((half\([^()]+\))\)\)\)\)')
_FP16_SQRT_PAT = re.compile(r'(?<!r)sqrt\(float\(abs\((half\([^()]+\))\)\)\)')
_FP16_LOG2_PAT = re.compile(r'half\(log2\(float\(abs\((half\([^()]+\))\)\)\)\)')
_HALF_FLOAT_LIT_PAT = re.compile(r'\bhalf([234]?)\(float\1\((-?\d+(?:\.\d+)?)\)\)')


def _sink_get_width_into_a2c(msl: str) -> str:
    """v25.3 A2C Sinking v2: moves unconditional `.get_width()/.get_height()` texture dimension queries
    (both `in.in_var_*` and immutable local `_N.xy` UVs) strictly inside `if (_a2c != 0u)`."""
    if '.get_width()' not in msl:
        return msl
    m_a2c = _SPEC_A2C_DECL_PAT.search(msl)
    if not m_a2c:
        return msl
    vb = m_a2c.group(1)
    m_gw = _GETW_A2C_BLOCK_PAT.search(msl)
    if not m_gw:
        return msl
    tex_expr, var_d, uv_expr = m_gw.group(2), m_gw.group(4), m_gw.group(5)
    if len(re.findall(rf'\b{re.escape(var_d)}\b', msl)) != 3:
        return msl
    a2c_pat = re.compile(
        rf'(if\s*\(\s*{re.escape(vb)}\s*!=\s*0u\s*\)\s*\{{\n)([ \t]*)(float2\s+_\d+\s*=\s*dfdx\({re.escape(var_d)}\);\n[ \t]*float2\s+_\d+\s*=\s*dfdy\({re.escape(var_d)}\);)'
    )
    m_if = a2c_pat.search(msl)
    if not m_if:
        return msl
    between = msl[m_gw.end():m_if.start()]
    if uv_expr.startswith('_'):
        uv_base = uv_expr.split('.')[0]
        if re.search(rf'\b{re.escape(uv_base)}(?:\.[xyzw]+)?\s*=(?!=)', between):
            return msl
    idx_m = re.search(r'\[(\*?_\d+)\]', tex_expr)
    if idx_m:
        idx_var = idx_m.group(1).lstrip('*')
        if re.search(rf'\b{re.escape(idx_var)}\s*=(?!=)', between):
            return msl
    indent = m_if.group(2)
    sunk_decl = f'{indent}float2 {var_d} = float2({tex_expr}.get_width(), {tex_expr}.get_height()) * {uv_expr};\n'
    s = msl[:m_gw.start()] + msl[m_gw.end():]
    s, n = a2c_pat.subn(lambda mo: mo.group(1) + sunk_decl + mo.group(2) + mo.group(3), s, count=1)
    return s if n == 1 else msl


def _upgrade_textures_to_half(msl: str) -> str:
    """v25.2 Native Apple A19 FP16 Texture Sampling (`texture2d<half>` / `texturecube<half>`):
    Halves TMU unpack register pressure and doubles FP16 throughput on all ~1,791 color-safe PS."""
    if 'texture2d<float>' not in msl and 'texturecube<float>' not in msl:
        return msl
    if '.read(' in msl or '.gather(' in msl or '.sample_compare(' in msl or 'depth2d' in msl or 'depthcube' in msl:
        return msl
    for ln in msl.splitlines():
        if _SAMPLE_CALL_CHECK_PAT.search(ln):
            if 'half4(g_Texture' in ln or 'float4(g_Texture' in ln or _BARE_F4_SAMPLE_PAT.match(ln):
                continue
            return msl
    s = (
        msl.replace('spvDescriptor<texture2d<float>>', 'spvDescriptor<texture2d<half>>')
           .replace('spvDescriptorArray<texture2d<float>>', 'spvDescriptorArray<texture2d<half>>')
           .replace('spvDescriptor<texturecube<float>>', 'spvDescriptor<texturecube<half>>')
           .replace('spvDescriptorArray<texturecube<float>>', 'spvDescriptorArray<texturecube<half>>')
    )
    s = _BARE_F4_SAMPLE_PAT.sub(r'\1float4(\2);', s)
    return s


def _cse_and_half_promote_psc(msl: str) -> str:
    """v25.3 PixelShaderConstants CSE & FP16 Constant Promotion:
    1. Eliminates ~13,150 redundant identical top-level PixelShaderConstants loads across 1,708 PS.
    2. Promotes top-level float4 constant loads (and base ptr +0) used solely via `half4(_N)` / `half4(*_N)`
       directly to `const half4`, halving constant-buffer register footprint on Apple A19."""
    if 'PixelShaderConstants' not in msl:
        return msl
    lines = msl.splitlines()
    first_for_offset: dict[str, str] = {}
    dup_replacements: dict[str, str] = {}
    remove_indices: set[int] = set()
    seen_branch = False

    for idx, ln in enumerate(lines):
        if ln.startswith(('    if ', '    if(', '    for ', '    for(', '    while ', '    while(', '    switch ')):
            seen_branch = True
        if seen_branch:
            continue
        m = _PSC_F4_LOAD_PAT.match(ln)
        if not m:
            continue
        var, off = m.group(2), (m.group(3) or '0')
        tail_txt = '\n'.join(lines[idx + 1:])
        if re.search(rf'\b{re.escape(var)}(?:\.[xyzw]+)?\s*=(?!=)', tail_txt):
            continue
        if re.search(rf'&\s*{re.escape(var)}\b', tail_txt):
            continue
        if off in first_for_offset:
            dup_replacements[var] = first_for_offset[off]
            remove_indices.add(idx)
        else:
            first_for_offset[off] = var

    if dup_replacements:
        dup_pat = re.compile(r'\b(' + '|'.join(re.escape(k) for k in sorted(dup_replacements, key=len, reverse=True)) + r')\b')
        lines = [dup_pat.sub(lambda mo: dup_replacements[mo.group(1)], ln) for idx, ln in enumerate(lines) if idx not in remove_indices]

    full_txt = '\n'.join(lines)
    for var in list(first_for_offset.values()):
        decl_pat = re.compile(
            rf'^    float4 {re.escape(var)} = (\*\(reinterpret_cast<const constant float4\*>\(g_PushConstants\.PixelShaderConstants(?:\s*\+\s*\d+ul)?\)\));$',
            re.MULTILINE,
        )
        md = decl_pat.search(full_txt)
        if not md:
            continue
        rest = full_txt[md.end():]
        bare_cnt = len(re.findall(rf'\b{re.escape(var)}\b', rest))
        h4_cnt = len(re.findall(rf'\bhalf4\({re.escape(var)}\)', rest))
        if bare_cnt > 0 and bare_cnt == h4_cnt:
            new_decl = f'    const half4 {var} = half4({md.group(1)});'
            rest_new = re.sub(rf'\bhalf4\({re.escape(var)}\)', var, rest)
            full_txt = full_txt[:md.start()] + new_decl + rest_new

    for mp in list(_PSC_PTR0_PAT.finditer(full_txt)):
        var = mp.group(2)
        m_cur = re.search(
            rf'^    const constant float4\* {re.escape(var)} = reinterpret_cast<const constant float4\*>\(g_PushConstants\.PixelShaderConstants\);$',
            full_txt,
            re.MULTILINE,
        )
        if not m_cur:
            continue
        rest = full_txt[m_cur.end():]
        bare_cnt = len(re.findall(rf'\b{re.escape(var)}\b', rest))
        h4_cnt = len(re.findall(rf'\bhalf4\(\*{re.escape(var)}\)', rest))
        if bare_cnt > 0 and bare_cnt == h4_cnt:
            new_decl = f'    const half4 {var} = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants)));'
            rest_new = re.sub(rf'\bhalf4\(\*{re.escape(var)}\)', var, rest)
            full_txt = full_txt[:m_cur.start()] + new_decl + rest_new

    if msl.endswith('\n') and not full_txt.endswith('\n'):
        full_txt += '\n'
    return full_txt


def _promote_ro_f4_to_half(msl: str) -> str:
    """v25.3 Promotes immutable float4 literal vectors and float4(half_tex.sample(...)) temporaries
    directly to `const half4` when every use is strictly `half(...)` / `half4(...)`."""
    s = msl
    for m in list(_RO_F4_LIT_VEC_PAT.finditer(s)):
        var = m.group(1)
        m_cur = re.search(
            rf'^    float4 {re.escape(var)} = float4\((-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?)\);$',
            s,
            re.MULTILINE,
        )
        if not m_cur:
            continue
        raw_vals = [m_cur.group(k) for k in (1, 2, 3, 4)]
        if any(abs(float(rv)) > 65504.0 for rv in raw_vals):
            continue
        rest = s[m_cur.end():]
        if re.search(rf'\b{re.escape(var)}(?:\.[xyzw]+)?\s*=(?!=)', rest):
            continue
        bare_cnt = len(re.findall(rf'\b{re.escape(var)}\b', rest))
        h_comp_cnt = len(re.findall(rf'\bhalf\({re.escape(var)}\.[xyzw]\)', rest))
        h4_cnt = len(re.findall(rf'\bhalf4\({re.escape(var)}\)', rest))
        if bare_cnt > 0 and bare_cnt == (h_comp_cnt + h4_cnt):
            vals = ', '.join(f'{rv}h' for rv in raw_vals)
            new_decl = f'    const half4 {var} = half4({vals});'
            rest_new = re.sub(rf'\bhalf\(({re.escape(var)}\.[xyzw])\)', r'\1', rest)
            rest_new = re.sub(rf'\bhalf4\({re.escape(var)}\)', var, rest_new)
            s = s[:m_cur.start()] + new_decl + rest_new

    if 'texture2d<half>' in s or 'texturecube<half>' in s:
        for m in list(_F4_WRAP_SAMPLE_PAT.finditer(s)):
            var = m.group(1)
            m_cur = re.search(
                rf'^    float4 {re.escape(var)} = float4\((g_Texture(?:2D|Cube)DescriptorHeap\[[^\]]+\]\.sample\([^;\n]+\))\);$',
                s,
                re.MULTILINE,
            )
            if not m_cur:
                continue
            rest = s[m_cur.end():]
            if re.search(rf'\b{re.escape(var)}(?:\.[xyzw]+)?\s*=(?!=)', rest):
                continue
            bare_cnt = len(re.findall(rf'\b{re.escape(var)}\b', rest))
            h4_cnt = len(re.findall(rf'\bhalf4\({re.escape(var)}\)', rest))
            if bare_cnt > 0 and bare_cnt == h4_cnt:
                new_decl = f'    const half4 {var} = {m_cur.group(1)};'
                rest_new = re.sub(rf'\bhalf4\({re.escape(var)}\)', var, rest)
                s = s[:m_cur.start()] + new_decl + rest_new
    return s


def _rewrite_clamp01_to_saturate(msl: str) -> str:
    """v25.3 Rewrites balanced `clamp(X, halfN(0.0h?), halfN(1.0h?))` -> `saturate(X)` (0-cycle ALU mod on A19)."""
    if 'clamp(' not in msl:
        return msl
    out: list[str] = []
    i = 0
    n = len(msl)
    while i < n:
        idx = msl.find('clamp(', i)
        if idx == -1:
            out.append(msl[i:])
            break
        if idx > 0 and (msl[idx - 1].isalnum() or msl[idx - 1] == '_'):
            out.append(msl[i:idx + 6])
            i = idx + 6
            continue
        depth = 1
        j = idx + 6
        while j < n and depth > 0:
            ch = msl[j]
            if ch == '(':
                depth += 1
            elif ch == ')':
                depth -= 1
            j += 1
        if depth != 0:
            out.append(msl[i:])
            break
        inner_opt = _rewrite_clamp01_to_saturate(msl[idx + 6:j - 1])
        args: list[str] = []
        d2 = 0
        s0 = 0
        for k, ch in enumerate(inner_opt):
            if ch == '(':
                d2 += 1
            elif ch == ')':
                d2 -= 1
            elif ch == ',' and d2 == 0:
                args.append(inner_opt[s0:k])
                s0 = k + 1
        args.append(inner_opt[s0:])
        if len(args) == 3:
            a1, a2 = args[1].strip(), args[2].strip()
            m1 = re.fullmatch(r'half([234]?)\(0\.0h?\)', a1)
            m2 = re.fullmatch(r'half([234]?)\(1\.0h?\)', a2)
            if m1 and m2 and m1.group(1) == m2.group(1):
                out.append(msl[i:idx])
                out.append(f'saturate({args[0].strip()})')
                i = j
                continue
        out.append(msl[i:idx])
        out.append(f'clamp({inner_opt})')
        i = j
    return ''.join(out)



_VSC_F4_LOAD_PAT = re.compile(
    r'^(    )float4 (_\d+) = \*\(reinterpret_cast<const constant float4\*>\(g_PushConstants\.VertexShaderConstants(?:\s*\+\s*(\d+)ul)?\)\);$'
)
_LOCAL_F4_DECL_PAT = re.compile(r'^    float4 (_\d+) = ([^;\n]+);$')
_LOCAL_F4_COPY_PAT = re.compile(r'^    float4 (_\d+) = (_\d+);$')
_EARLY_OC0_W_PAT = re.compile(
    r'^(    float4 param_var_oC0;\n    param_var_oC0\.w = [^;\n]+;\n)',
    re.MULTILINE,
)
_STD_TAIL_SPLIT_PAT = re.compile(
    r'\n(    if \((_\d+) != 0u\)\n    \{\n        float (_\d+) = \*\(reinterpret_cast<const constant float\*>\(g_PushConstants\.SharedConstants \+ 272ul\)\);\n        if \(\(param_var_oC0\.w - \3\) < 0\.0\)\n        \{\n            discard_fragment\(\);\n        \}\n    \}\n    else\n    \{\n)(        if \((_\d+) != 0u\)\n        \{[^{}]*\}\n)(    \})',
    re.DOTALL,
)


def _strip_outer_call(expr: str, prefix: str) -> str | None:
    if not (expr.startswith(prefix) and expr.endswith(')')):
        return None
    depth = 0
    for k in range(len(prefix) - 1, len(expr)):
        ch = expr[k]
        if ch == '(':
            depth += 1
        elif ch == ')':
            depth -= 1
            if depth == 0:
                return expr[len(prefix):-1] if k == len(expr) - 1 else None
    return None


_HALF4_FLOAT4_LIT4_PAT = re.compile(
    r'\bhalf4\(float4\((-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?)\)\)'
)


def _clean_redundant_half_casts(msl: str) -> str:
    """v25.5 Collapses redundant `half4(half4(X))` -> `half4(X)`, `half(half(X))` -> `half(X)`,
    and `half4(float4(a, b, c, d))` literal vectors -> `half4(ah, bh, ch, dh)` with exact paren balancing."""
    def _repl_lit4(m):
        vals = [m.group(k) for k in (1, 2, 3, 4)]
        if any(abs(float(v)) > 65504.0 for v in vals):
            return m.group(0)
        return 'half4(' + ', '.join(f'{v}h' for v in vals) + ')'
    s = _HALF4_FLOAT4_LIT4_PAT.sub(_repl_lit4, msl)
    for outer, inner in (('half4(', 'half4('), ('half(', 'half(')):
        needle = outer + inner
        while needle in s:
            out: list[str] = []
            i = 0
            n = len(s)
            changed = False
            while i < n:
                idx = s.find(needle, i)
                if idx == -1:
                    out.append(s[i:])
                    break
                if idx > 0 and (s[idx - 1].isalnum() or s[idx - 1] == '_'):
                    out.append(s[i:idx + len(outer)])
                    i = idx + len(outer)
                    continue
                # Find matching close paren for outer call
                d = 0
                j = idx + len(outer) - 1
                while j < n:
                    if s[j] == '(':
                        d += 1
                    elif s[j] == ')':
                        d -= 1
                        if d == 0:
                            break
                    j += 1
                if d != 0:
                    out.append(s[i:])
                    break
                inner_str = s[idx + len(outer):j]
                # Strip outer only if inner call spans the entire inner_str!
                if _strip_outer_call(inner_str, inner) is not None:
                    out.append(s[i:idx])
                    out.append(inner_str)
                    i = j + 1
                    changed = True
                else:
                    out.append(s[i:idx + len(outer)])
                    i = idx + len(outer)
            s = ''.join(out)
            if not changed:
                break
    return s


def _cse_vs_constants(msl: str) -> tuple[str, int]:
    """v25.4 Bit-exact VertexShaderConstants CSE (strict FP32, preserves [[position, invariant]]):
    Deduplicates identical top-level float4 VertexShaderConstants loads across all 1,513 VS."""
    if 'VertexShaderConstants' not in msl:
        return msl, 0
    lines = msl.splitlines()
    first_for_offset: dict[str, str] = {}
    dup_replacements: dict[str, str] = {}
    remove_indices: set[int] = set()
    seen_branch = False

    for idx, ln in enumerate(lines):
        if ln.startswith(('    if ', '    if(', '    for ', '    for(', '    while ', '    while(', '    switch ')):
            seen_branch = True
        if seen_branch:
            continue
        m = _VSC_F4_LOAD_PAT.match(ln)
        if not m:
            continue
        var, off = m.group(2), (m.group(3) or '0')
        tail_txt = '\n'.join(lines[idx + 1:])
        if re.search(rf'\b{re.escape(var)}(?:\.[xyzw]+)?\s*=(?!=)', tail_txt):
            continue
        if re.search(rf'&\s*{re.escape(var)}\b', tail_txt):
            continue
        if off in first_for_offset:
            dup_replacements[var] = first_for_offset[off]
            remove_indices.add(idx)
        else:
            first_for_offset[off] = var

    if not dup_replacements:
        return msl, 0
    dup_pat = re.compile(r'\b(' + '|'.join(re.escape(k) for k in sorted(dup_replacements, key=len, reverse=True)) + r')\b')
    out_lines = [
        dup_pat.sub(lambda mo: dup_replacements[mo.group(1)], ln)
        for idx, ln in enumerate(lines)
        if idx not in remove_indices
    ]
    out = '\n'.join(out_lines)
    if msl.endswith('\n'):
        out += '\n'
    return out, len(dup_replacements)


def _promote_pure_half_f4_regs(msl: str) -> tuple[str, int]:
    """v25.4 Fixed-Point Pure-Half Scratch Register Promotion:
    Promotes local `float4 _N` scratch registers & copy aliases to native `half4 _N` whenever
    EVERY write is `float4(...)`/`float(...)` and EVERY read is strictly `half4(_N)`/`half(_N.c)`
    or a copy to another promoted `half4` variable. Eliminates ~24,185 FP32 scratch regs across 1,714 PS!"""
    lines = msl.splitlines()
    fn_start = -1
    for idx, ln in enumerate(lines):
        if ln.startswith('fragment '):
            fn_start = idx
            break
    if fn_start < 0:
        return msl, 0

    candidates: dict[str, tuple[int, str]] = {}
    seen_vars: Counter = Counter()
    for idx in range(fn_start + 1, len(lines)):
        m = _LOCAL_F4_DECL_PAT.match(lines[idx])
        if m:
            v, rhs = m.group(1), m.group(2)
            seen_vars[v] += 1
            candidates[v] = (idx, rhs)

    cand_set = {
        v for v, (idx, rhs) in candidates.items()
        if seen_vars[v] == 1 and '&' not in rhs
    }
    if not cand_set:
        return msl, 0

    var_lines: dict[str, list[int]] = {v: [] for v in cand_set}
    tok_re = re.compile(r'\b_\d+\b')
    for idx in range(fn_start + 1, len(lines)):
        for tok in set(tok_re.findall(lines[idx])):
            if tok in var_lines:
                var_lines[tok].append(idx)

    changed = True
    while changed:
        changed = False
        to_drop: set[str] = set()
        for v in cand_set:
            decl_idx, _ = candidates[v]
            for idx in var_lines[v]:
                if idx == decl_idx:
                    continue
                if idx < decl_idx:
                    to_drop.add(v)
                    break
                ln = lines[idx]
                s = ln.strip()
                mc = _LOCAL_F4_COPY_PAT.match(ln)
                if mc and mc.group(2) == v:
                    if mc.group(1) not in cand_set:
                        to_drop.add(v)
                        break
                    continue
                if re.match(rf'^{re.escape(v)}\s*=\s*', s):
                    if not re.match(rf'^{re.escape(v)}\s*=\s*float4\(', s):
                        to_drop.add(v)
                        break
                    rhs_part = s[s.index('=') + 1:]
                    cleaned = re.sub(rf'\bhalf4\({re.escape(v)}\)', '', rhs_part)
                    cleaned = re.sub(rf'\bhalf\({re.escape(v)}\.[xyzw]\)', '', cleaned)
                    if re.search(rf'\b{re.escape(v)}\b', cleaned):
                        to_drop.add(v)
                        break
                    continue
                if re.match(rf'^{re.escape(v)}\.[xyzw]\s*=\s*', s):
                    if not re.match(rf'^{re.escape(v)}\.[xyzw]\s*=\s*float\(', s):
                        to_drop.add(v)
                        break
                    rhs_part = s[s.index('=') + 1:]
                    cleaned = re.sub(rf'\bhalf4\({re.escape(v)}\)', '', rhs_part)
                    cleaned = re.sub(rf'\bhalf\({re.escape(v)}\.[xyzw]\)', '', cleaned)
                    if re.search(rf'\b{re.escape(v)}\b', cleaned):
                        to_drop.add(v)
                        break
                    continue
                if re.match(rf'^{re.escape(v)}\.[xyzw]+\s*=', s):
                    to_drop.add(v)
                    break
                cleaned = re.sub(rf'\bhalf4\({re.escape(v)}\)', '', s)
                cleaned = re.sub(rf'\bhalf\({re.escape(v)}\.[xyzw]\)', '', cleaned)
                if re.search(rf'\b{re.escape(v)}\b', cleaned):
                    to_drop.add(v)
                    break
        if to_drop:
            cand_set -= to_drop
            changed = True

    if not cand_set:
        return msl, 0

    alt = '|'.join(re.escape(v) for v in sorted(cand_set, key=len, reverse=True))
    re_h4_use = re.compile(rf'\bhalf4\(({alt})\)')
    re_h1_use = re.compile(rf'\bhalf\(({alt})\.([xyzw])\)')
    re_whole_assign = re.compile(rf'^([ \t]*)(({alt})\s*=\s*)float4\(')
    re_comp_assign = re.compile(rf'^([ \t]*)(({alt})\.[xyzw]\s*=\s*)float\(')

    new_lines = list(lines)
    for idx in range(fn_start + 1, len(new_lines)):
        ln = new_lines[idx]
        md = _LOCAL_F4_DECL_PAT.match(ln)
        if md and md.group(1) in cand_set:
            v, rhs = md.group(1), md.group(2)
            rhs = re_h4_use.sub(r'\1', rhs)
            rhs = re_h1_use.sub(r'\1.\2', rhs)
            stripped = _strip_outer_call(rhs, 'float4(')
            if rhs == 'float4(0.0)':
                new_lines[idx] = f'    half4 {v} = half4(0.0h);'
            elif rhs in cand_set:
                new_lines[idx] = f'    half4 {v} = {rhs};'
            elif stripped is not None and stripped.startswith('half4(') and stripped.endswith(')'):
                new_lines[idx] = f'    half4 {v} = {stripped};'
            elif stripped is not None:
                new_lines[idx] = f'    half4 {v} = half4({stripped});'
            else:
                new_lines[idx] = f'    half4 {v} = half4({rhs});'
            continue
        ln = re_h4_use.sub(r'\1', ln)
        ln = re_h1_use.sub(r'\1.\2', ln)
        ln = re_whole_assign.sub(r'\1\2half4(', ln)
        ln = re_comp_assign.sub(r'\1\2half(', ln)
        new_lines[idx] = ln

    out = '\n'.join(new_lines)
    if msl.endswith('\n'):
        out += '\n'
    return out, len(cand_set)


def _hoist_early_discard(msl: str) -> tuple[str, bool]:
    """v25.4 Automatic Early-Discard Hoisting for Alpha-Test Foliage (`spec == 2`):
    Runs AFTER `_ez` generation so opaque `_ez` shaders keep `[[early_fragment_tests]]`, while
    alpha-test foliage shaders discard transparent pixels right after `param_var_oC0.w` is computed —
    skipping ~89 lines of lighting/normals/fog ALU and extra texture samples on discarded quads!"""
    if 'discard_fragment' not in msl:
        return msl, False
    m_at = _SPEC_AT_DECL_PAT.search(msl)
    m_a2c = _SPEC_A2C_DECL_PAT.search(msl)
    m_tail = _STD_TAIL_SPLIT_PAT.search(msl)
    if not (m_at and m_a2c and m_tail):
        return msl, False
    va, vb = m_at.group(1), m_a2c.group(1)
    if m_tail.group(2) != va or m_tail.group(5) != vb:
        return msl, False
    m_w = _EARLY_OC0_W_PAT.search(msl)
    if not m_w:
        return msl, False
    between = msl[m_w.end():m_tail.start()]
    # v25.9 FULL EARLY-DISCARD: Apple Silicon Metal 3 demotes discarded lanes to helper invocations,
    # so hoisting above trailing texture samples skips redundant normal/shadow fetches & lighting ALU
    # while forbidding explicit derivatives (dfdx/dfdy/fwidth) or nested discards in `between`.
    if ('discard_fragment' in between or 'dfdx(' in between or 'dfdy(' in between or 'fwidth(' in between):
        return msl, False
    oc0_writes = re.findall(r'^[ \t]*param_var_oC0(?:\.[xyzw]+)?\s*=\s*[^;\n]+;', between, re.M)
    for wr in oc0_writes:
        if 'param_var_oC0).w))' in wr or 'param_var_oC0.w)' in wr:
            continue
        return msl, False
    b_lines = len(between.splitlines())
    b_samples = between.count('.sample(') + between.count('.read(')
    if b_lines < 5 and b_samples < 1:
        return msl, False

    ref_var = m_tail.group(3)
    early_at = (
        f'    if ({va} != 0u)\n'
        f'    {{\n'
        f'        float {ref_var} = *(reinterpret_cast<const constant float*>(g_PushConstants.SharedConstants + 272ul));\n'
        f'        if ((param_var_oC0.w - {ref_var}) < 0.0)\n'
        f'        {{\n'
        f'            discard_fragment();\n'
        f'        }}\n'
        f'    }}\n'
    )
    a2c_inner = m_tail.group(4)
    a2c_lines = [ln[4:] if ln.startswith('    ') else ln for ln in a2c_inner.splitlines()]
    if not a2c_lines or a2c_lines[0] != f'    if ({vb} != 0u)':
        return msl, False
    a2c_lines[0] = f'    if ({va} == 0u && {vb} != 0u)'
    tail_a2c = '\n' + '\n'.join(a2c_lines)
    out = msl[:m_w.end()] + early_at + msl[m_w.end():m_tail.start()] + tail_a2c + msl[m_tail.end():]
    return out, True


def optimize_msl_ps_peephole(msl: str, promote_half4_out: bool = True, promote_half_tex: bool = True) -> str:
    """v25.3 CLEAN-A19 Global MSL Peephole Optimizer for all ~1,785 color-safe fast-math fragment shaders:
    1. Fixes half(+-3.4e38) INF-overflow clamps -> half(-65504.0h), half(65504.0h)
    2. Sinks `.get_width()/.get_height()` inside `if (_a2c != 0u)` (including local UV vars)
    3. Upgrades `texture2d<float>` / `texturecube<float>` -> `<half>` (native 16-bit TMU sampling)
    4. Deduplicates top-level PixelShaderConstants loads (CSE) and promotes half4-only loads to `const half4`
    5. Promotes read-only float4 literal vectors and half4-only texture samples to `const half4`
    6. Promotes `rsqrt/sqrt/log2` on already-half values to native Apple A19 FP16 SFU instructions
    7. Folds `clamp(X, 0, 1)` -> 0-cycle `saturate(X)` and eliminates redundant Xenos `max(X, X)`
    8. Cleans redundant `halfN(floatN(lit))` casts -> `halfN(lith)`
    9. Promotes `float4 out_var_SV_Target0 [[color(0)]]` -> `half4` (halves RGBA8Unorm TBDR tile regs)."""
    s = _CLAMP_HALF_INF_PAT.sub('half(-65504.0h), half(65504.0h)', msl)
    s = _sink_get_width_into_a2c(s)
    if promote_half_tex:
        s = _upgrade_textures_to_half(s)
    s = _cse_and_half_promote_psc(s)
    s = _promote_ro_f4_to_half(s)
    # v25.6 BLACK-TEXTURE FIX: floor rsqrt/log2 inputs in FP32 (>= 1e-8f) so 0.0h NEVER becomes +-Inf/NaN under -ffast-math!
    s = _FP16_RSQRT_PAT.sub(r'half(rsqrt(precise::max(float(abs(\1)), 1e-8f)))', s)
    s = _FP16_SQRT_PAT.sub(r'float(sqrt(abs(\1)))', s)
    s = _FP16_LOG2_PAT.sub(r'half(log2(precise::max(float(abs(\1)), 1e-8f)))', s)
    s = _rewrite_clamp01_to_saturate(s)
    s = _MAX_SELF_PAT.sub(r'(\1)', s)
    s = _HALF_FLOAT_LIT_PAT.sub(lambda m: f'half{m.group(1)}({m.group(2)}h)' if m.group(1) else f'half({m.group(2)}h)', s)
    s, _ = _promote_pure_half_f4_regs(s)
    s = _clean_redundant_half_casts(s)
    if promote_half4_out and '[[depth(' not in s and '[[color(1)]]' not in s:
        if _OUT_COLOR0_F4_PAT.search(s) and _OUT_COLOR0_ASSIGN_PAT.search(s):
            s = _OUT_COLOR0_F4_PAT.sub(r'\1half4\2', s, count=1)
            s = _OUT_COLOR0_ASSIGN_PAT.sub(r'\1half4(\2);', s)
    return s

def generate_opaque_ez_variant(msl: str, fn_name: str) -> tuple[str, str] | None:
    """v25.1 Direct MSL Opaque Early-Z Generator (`msl_ps_XXXX_ez`):
    When `g_SpecConstants` is ONLY used for alpha-test (`& 2u`) and alpha-to-coverage (`& 8u`),
    strips the dead `g_SpecConstants == 0` alpha-test/A2C branch, verifies ZERO remaining
    `discard_fragment()` calls, renames to `msl_ps_XXXX_ez`, and adds `[[early_fragment_tests]]`.
    Also allows Metal to DCE unused `.get_width()/.get_height()/dfdx/dfdy/log2/fwidth`!"""
    if _DEPTH_PS_PAT.search(msl) or 'discard_fragment' not in msl:
        return None
    if not _SPEC_TMP_DECL_PAT.search(msl) or not _SPEC_VAL_DECL_PAT.search(msl):
        return None
    m_at = _SPEC_AT_DECL_PAT.search(msl)
    m_a2c = _SPEC_A2C_DECL_PAT.search(msl)
    if not m_at or not m_a2c:
        return None
    va, vb = m_at.group(1), m_a2c.group(1)
    m_blk = _SPEC_TAIL_BLOCK_PAT.search(msl)
    if not m_blk or m_blk.group(1) != va or m_blk.group(2) != vb:
        return None

    s = msl[:m_blk.start()] + msl[m_blk.end():]
    s = _SPEC_TMP_DECL_PAT.sub('', s, count=1)
    s = _SPEC_VAL_DECL_PAT.sub('', s, count=1)
    s = re.sub(rf'^[ \t]*constant\s+uint\s+{re.escape(va)}\s*=\s*\(\s*g_SpecConstants\s*&\s*2u\s*\)\s*;\s*\n?', '', s, count=1, flags=re.MULTILINE)
    s = re.sub(rf'^[ \t]*constant\s+uint\s+{re.escape(vb)}\s*=\s*\(\s*g_SpecConstants\s*&\s*8u\s*\)\s*;\s*\n?', '', s, count=1, flags=re.MULTILINE)

    if 'discard_fragment' in s or 'g_SpecConstants' in s or 'function_constant(' in s:
        return None
    if re.search(rf'\b(?:{re.escape(va)}|{re.escape(vb)})\b', s):
        return None

    ez_fn = fn_name + '_ez'
    s = re.sub(rf'\b{re.escape(fn_name)}\b', ez_fn, s)
    s = re.sub(rf'\b{re.escape(fn_name)}_in\b', ez_fn + '_in', s)
    s = re.sub(rf'\b{re.escape(fn_name)}_out\b', ez_fn + '_out', s)
    s_tagged, ok = inject_early_fragment_tests(s, ez_fn)
    if not ok:
        return None
    return ez_fn, s_tagged


_DEPTH_PS_PAT = re.compile(r'\[\[depth\(|depth2d|depthcube|sample_compare')
_NAN_PS_PAT = re.compile(r'\b(?:isnan|isinf)\s*\(')
_SCALAR_COLOR_OUT_PAT = re.compile(r'\bfloat\s+\w+\s*\[\[color\(0\)\]\]')
# v23.10 SHADOW-SAFE: Naruto resolves shadow/depth maps to regular R32Float texture2d<float>.
# Screen-space/deferred shadow projection reads [[position]] (gl_FragCoord) + .sample(),
# and PCF/shadow-map PS compare sampled .x depth with <, >, <=, >=, step(), smoothstep().
_FRAGCOORD_PAT = re.compile(r'\[\[position\]\]')
_SHADOW_SAMPLE_CMP_PAT = re.compile(
    r'(?:\.sample\([^;\n]{1,180}\)\.x\s*(?:<=|>=|<|>)|(?:<=|>=|<|>)\s*[^;\n]{0,60}\.sample\([^;\n]{1,180}\)\.x|'
    r'\b(?:step|smoothstep)\s*\([^;\n]{0,120}\.sample\([^;\n]{1,180}\)\.x)'
)
# Only match true SSA temporaries (_123), NEVER XenosRecomp reused local registers (r0..r31)
# which caused massive false positives on cel-shaded world/character shaders in v23.10!
_SAMPLE_SSA_ASSIGN_PAT = re.compile(
    r'\b(_\d+)(?:\.[xyzw]{1,4})?\s*=\s*[^;\n]*\.(?:sample|read)\('
)
_FP16_FORBID_PAT = re.compile(
    r'\[\[depth\(|depth2d|depthcube|sample_compare|\[\[position\]\]|\b(?:isnan|isinf)\s*\('
)


def has_shadow_depth_cmp(msl: str) -> bool:
    """v25.11 Exact R32Float Shadow-Map Depth-Compare Guard:
    Detects direct (.sample().x < z), step/smoothstep on sampled .x, and 1-hop scalar SSA
    depth-difference chains (_M = _N.x - z; _M < 0.0 / step(0.0, _M)) so character & world
    shadow receivers stay strictly FP32 (texture2d<float>, -fno-fast-math) with zero false
    positives on cel-shaded dot() lighting or .w alpha-test."""
    if '.sample(' not in msl and '.read(' not in msl:
        return False
    if _SHADOW_SAMPLE_CMP_PAT.search(msl):
        return True
    seen_vars = set(_SAMPLE_SSA_ASSIGN_PAT.findall(msl))
    if not seen_vars:
        return False
    alt = '|'.join(re.escape(v) for v in sorted(seen_vars, key=len, reverse=True))
    # 1. Direct comparison or step/smoothstep on sampled .x (including inline (_N.x - z) < 0.0)
    if re.search(
        rf'(?:\b(?:{alt})\.x\s*(?:<=|>=|<|>)|(?:<=|>=|<|>)\s*(?:{alt})\.x\b|'
        rf'\(\s*(?:{alt})\.x\s*-\s*[^;\n]{{1,64}}\)\s*(?:<=|>=|<|>)|'
        rf'\(\s*[^;\n]{{1,64}}\s*-\s*(?:{alt})\.x\s*\)\s*(?:<=|>=|<|>)|'
        rf'\b(?:step|smoothstep)\s*\([^;\n]{{0,120}}\b(?:{alt})\.x\b)',
        msl,
    ):
        return True
    # 2. 1-hop scalar SSA propagation: float _M = _N.x; or float _M = _N.x - z; (or z - _N.x)
    hop_pat = re.compile(
        rf'\bfloat\s+(_\d+)\s*=\s*(?:'
        rf'(?:{alt})\.x\s*;|'
        rf'(?:{alt})\.x\s*-\s*[^;\n]{{1,64}};|'
        rf'[^;\n]{{1,64}}-\s*(?:{alt})\.x\s*;)'
    )
    hop_vars = set(hop_pat.findall(msl))
    if hop_vars:
        halt = '|'.join(re.escape(v) for v in sorted(hop_vars, key=len, reverse=True))
        if re.search(
            rf'(?:\b(?:{halt})\s*(?:<=|>=|<|>)|(?:<=|>=|<|>)\s*(?:{halt})\b|'
            rf'\b(?:step|smoothstep)\s*\([^;\n]{{0,120}}\b(?:{halt})\b)',
            msl,
        ):
            return True
    return False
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
    if _DEPTH_PS_PAT.search(msl):
        return False, 'depth'
    if _NAN_PS_PAT.search(msl):
        return False, 'nan'
    if _SCALAR_COLOR_OUT_PAT.search(msl):
        return False, 'scalar'
    if '.sample(' in msl or '.read(' in msl:
        if _FRAGCOORD_PAT.search(msl):
            return False, 'fragcoord'
        if has_shadow_depth_cmp(msl):
            return False, 'shadow_cmp'
    return True, 'ok'


# SPIR-V opcodes for SSA-graph RelaxedPrecision (FP16) injection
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
_FLOAT_CMP_OPS = {180, 181, 182, 183, 184, 185, 186, 187, 188, 189, 190, 191}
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
# Safe GLSL.std.450 instructions for FP16 (no Pow/Exp/Log/Sqrt/Length/Distance/Cross/Normalize!)
_SAFE_FP16_EXT_OPS = {
    4,   # FAbs
    6,   # FSign
    8,   # Floor
    9,   # Ceil
    10,  # Fract
    37,  # FMin
    40,  # FMax
    43,  # FClamp
    46,  # FMix
    48,  # Step
    49,  # SmoothStep
    50,  # Fma
    79,  # NMin
    80,  # NMax
    81,  # NClamp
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


def inject_spirv_relaxed_precision(spv_bytes: bytes, tier: str = 'full') -> tuple[bytes, int, int]:
    """Injects SPIR-V OpDecorate %id RelaxedPrecision into SSA color/lighting ALU ops before
    spirv-opt --convert-relaxed-to-half.
    v23.9 fix:
    - Never back-propagates FP32 taint through reused OpVariable/OpStore/OpAccessChain slots
      (which previously tainted 100% of XenosRecomp r0..r31 registers and gave fp16Full=0!).
    - Keeps UV coordinates, LOD/bias/grad, shadow Dref, derivatives, FragDepth, Bitcast,
      FDiv, and transcendental/distance ExtInst (Pow/Exp/Log/Sqrt/Normalize/Length/Distance)
      in exact FP32 while promoting color/lighting/toon/fog SSA math to real OpTypeFloat 16 (half4).
    Returns (patched_spv_bytes, total_decorated, alu_decorated)."""
    if len(spv_bytes) < 20 or (len(spv_bytes) & 3) != 0:
        return spv_bytes, 0, 0
    words = list(struct.unpack(f'<{len(spv_bytes) // 4}I', spv_bytes))
    if words[0] != 0x07230203:
        return spv_bytes, 0, 0

    n = len(words)
    float32_types: set[int] = set()
    vec_float32_types: set[int] = set()
    already_relaxed: set[int] = set()
    frag_depth_vars: set[int] = set()

    res_type_of: dict[int, int] = {}
    op_of: dict[int, int] = {}
    ext_op_of: dict[int, int] = {}
    ssa_deps_of: dict[int, list[int]] = {}
    # fp32_backprop: backward-propagates through pure SSA chain (for UV coords / derivatives / FragDepth)
    # fp32_local_only: keeps only this specific ID undecorated (Pow/Sqrt/Normalize/Bitcast/Load)
    fp32_backprop: set[int] = set()
    fp32_local_only: set[int] = set()

    insert_pos = 5
    seen_post_annot = False

    at = 5
    while at < n:
        w = words[at]
        wc = w >> 16
        op = w & 0xFFFF
        if wc == 0 or at + wc > n:
            return spv_bytes, 0, 0
        if not seen_post_annot:
            if op in _PRE_TYPE_OPS:
                insert_pos = at + wc
            else:
                seen_post_annot = True

        if op == _OP_DECORATE and wc >= 3:
            tid, dec = words[at + 1], words[at + 2]
            if dec == 0:
                already_relaxed.add(tid)
            elif dec == 11 and wc >= 4 and words[at + 3] == 22:  # BuiltIn FragDepth
                frag_depth_vars.add(tid)
        elif op == _OP_TYPE_FLOAT and wc >= 3 and words[at + 2] == 32:
            float32_types.add(words[at + 1])
        elif op == _OP_TYPE_VECTOR and wc >= 4:
            if words[at + 2] in float32_types:
                vec_float32_types.add(words[at + 1])
        elif op == _OP_STORE and wc >= 3:
            ptr_id, val_id = words[at + 1], words[at + 2]
            if ptr_id in frag_depth_vars:
                fp32_backprop.add(val_id)
        elif op in _IMAGE_COLOR_SAMPLE_OPS or op in _IMAGE_DREF_OPS or op == _OP_IMAGE_GATHER:
            if wc >= 5:
                ty, rid = words[at + 1], words[at + 2]
                res_type_of[rid] = ty
                op_of[rid] = op
                fp32_backprop.add(words[at + 4])  # UV coordinate stays strict FP32
                for k in range(5, wc):
                    if op in _IMAGE_COLOR_SAMPLE_OPS and k == 5:
                        continue  # ImageOperands bitmask
                    if op in _IMAGE_DREF_OPS and k == 6:
                        continue  # ImageOperands bitmask
                    fp32_backprop.add(words[at + k])
                if op in _IMAGE_DREF_OPS or op == _OP_IMAGE_GATHER:
                    fp32_local_only.add(rid)
        elif op in _DERIV_OPS and wc >= 4:
            fp32_backprop.add(words[at + 2])
            fp32_backprop.add(words[at + 3])
        elif op in (_OP_CONVERT_F_TO_U, _OP_CONVERT_F_TO_S, _OP_BITCAST) and wc >= 4:
            fp32_local_only.add(words[at + 2])
        elif op == _OP_FDIV and wc >= 5:
            # Keep projective divides (e.g. shadow clip.z / clip.w) in exact FP32
            fp32_backprop.add(words[at + 2])
            fp32_backprop.add(words[at + 3])
            fp32_backprop.add(words[at + 4])
        elif op in _FLOAT_CMP_OPS and wc >= 5:
            # Keep ALL float depth/shadow/threshold comparison operands in exact FP32
            fp32_backprop.add(words[at + 3])
            fp32_backprop.add(words[at + 4])
        elif op in (_OP_ACCESS_CHAIN, _OP_IN_BOUNDS_ACCESS_CHAIN) and wc >= 4:
            for k in range(4, wc):
                fp32_local_only.add(words[at + k])
        elif op == _OP_EXT_INST and wc >= 5:
            ty, rid, ext_op = words[at + 1], words[at + 2], words[at + 4]
            res_type_of[rid] = ty
            op_of[rid] = op
            ext_op_of[rid] = ext_op
            ssa_deps_of[rid] = list(words[at + 5:at + wc])
            if ext_op not in _SAFE_FP16_EXT_OPS:
                fp32_local_only.add(rid)
        elif op in _ARITH_PROMOTABLE_OPS and wc >= 4:
            ty, rid = words[at + 1], words[at + 2]
            res_type_of[rid] = ty
            op_of[rid] = op
            if op == _OP_VECTOR_SHUFFLE and wc >= 5:
                ssa_deps_of[rid] = [words[at + 3], words[at + 4]]
            elif op == _OP_COMPOSITE_EXTRACT and wc >= 4:
                ssa_deps_of[rid] = [words[at + 3]]
            elif op == _OP_COMPOSITE_INSERT and wc >= 5:
                ssa_deps_of[rid] = [words[at + 3], words[at + 4]]
            elif op == _OP_PHI:
                ssa_deps_of[rid] = [words[at + k] for k in range(3, wc, 2)]
            else:
                ssa_deps_of[rid] = list(words[at + 3:at + wc])
        at += wc

    if frag_depth_vars:
        return spv_bytes, 0, 0

    all_f32 = float32_types | vec_float32_types
    keep_fp32 = set(fp32_backprop)
    stack = list(fp32_backprop)
    while stack:
        cur = stack.pop()
        for dep in ssa_deps_of.get(cur, ()):
            if dep not in keep_fp32:
                keep_fp32.add(dep)
                stack.append(dep)
    keep_fp32.update(fp32_local_only)

    to_decorate: list[int] = []
    alu_dec = 0
    for rid, ty in sorted(res_type_of.items()):
        if ty not in all_f32 or rid in keep_fp32 or rid in already_relaxed:
            continue
        op = op_of.get(rid, 0)
        if op in _ARITH_PROMOTABLE_OPS or op == _OP_EXT_INST:
            to_decorate.append(rid)
            alu_dec += 1
        elif op in _IMAGE_COLOR_SAMPLE_OPS and tier == 'full':
            to_decorate.append(rid)

    if not to_decorate or alu_dec == 0:
        return spv_bytes, 0, 0

    dec_words: list[int] = []
    dec_hdr = (3 << 16) | _OP_DECORATE
    for tid in to_decorate:
        dec_words.extend((dec_hdr, tid, 0))
    out_words = words[:insert_pos] + dec_words + words[insert_pos:]
    return struct.pack(f'<{len(out_words)}I', *out_words), len(to_decorate), alu_dec


_FC_ATTR_PAT = re.compile(r'\[\[function_constant\((\d+)\)\]\]')
_FC0_DECL_PAT = re.compile(
    r'^[ \t]*constant\s+(uint|int|bool)\s+([A-Za-z_]\w*)\s*\[\[function_constant\(0\)\]\]\s*;\s*$',
    re.MULTILINE,
)


def prepare_shader_for_batch(msl: str, fn_name: str, ns_name: str) -> tuple[str | None, str | None]:
    """Isolates a shader's helper structs/templates/functions inside `namespace <ns_name>` while
    keeping the vertex/fragment entry point at global scope with its exact `msl_*` symbol name.
    v24.0: Supports shaders with a single [[function_constant(0)]] scalar by hoisting it to a
    shared file-scope `_batch_fc0`, cutting metallib link from 21 min down to ~1 min."""
    fc_indices = _FC_ATTR_PAT.findall(msl)
    fc0_type: str | None = None
    fc0_var: str | None = None
    if fc_indices:
        if fc_indices != ['0']:
            return None, None
        m_fc = _FC0_DECL_PAT.search(msl)
        if not m_fc:
            return None, None
        fc0_type, fc0_var = m_fc.group(1), m_fc.group(2)

    use_spec_hoist = (
        fc0_type == 'uint'
        and fc0_var == 'g_SpecConstants_tmp'
        and bool(_SPEC_VAL_DECL_PAT.search(msl))
    )
    body_lines = []
    for ln in msl.splitlines():
        s = ln.strip()
        if s.startswith(('#pragma clang diagnostic', '#include <metal_stdlib>', '#include <simd/simd.h>')) or s == 'using namespace metal;':
            continue
        if s.startswith('#'):
            return None, None
        if fc0_var and _FC0_DECL_PAT.match(ln):
            continue
        if use_spec_hoist and _SPEC_VAL_DECL_PAT.match(ln):
            continue
        body_lines.append(ln)
    clean = '\n'.join(body_lines).strip()

    pat = re.compile(
        rf'((?:\[\[early_fragment_tests\]\]\s+)?(?:vertex|fragment|kernel)\s+)([A-Za-z0-9_<>:*\s]+?)(\b{re.escape(fn_name)}\s*\()([\s\S]*?)(\)\s*\{{)',
        re.MULTILINE,
    )
    m = pat.search(clean)
    if not m:
        return None, None

    before = clean[:m.start()].strip()
    stage_kw, ret_ty, name_open, params, close_brace = m.groups()
    after_brace = clean[m.end():]

    depth = 1
    end_idx = None
    in_str = None
    esc = False
    for idx, ch in enumerate(after_brace):
        if esc:
            esc = False
            continue
        if in_str:
            if ch == '\\':
                esc = True
            elif ch == in_str:
                in_str = None
            continue
        if ch in ('"', "'"):
            in_str = ch
        elif ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                end_idx = idx
                break
    if end_idx is None or after_brace[end_idx + 1:].strip():
        return None, None

    entry_body = after_brace[:end_idx + 1]
    if use_spec_hoist:
        # Also replace `constant uint _N = (g_SpecConstants & 2u/8u);` with global file-scope aliases
        # so ZERO function-constant initializers exist inside any namespace!
        at_m = _SPEC_AT_DECL_PAT.search(before)
        if at_m:
            before = before[:at_m.start()] + before[at_m.end():]
            entry_body = re.sub(rf'\b{re.escape(at_m.group(1))}\b', '::_batch_spec_at', entry_body)
        a2c_m = _SPEC_A2C_DECL_PAT.search(before)
        if a2c_m:
            before = before[:a2c_m.start()] + before[a2c_m.end():]
            entry_body = re.sub(rf'\b{re.escape(a2c_m.group(1))}\b', '::_batch_spec_a2c', entry_body)
        before = re.sub(r'\bg_SpecConstants\b', '::_batch_spec', before)
        entry_body = re.sub(r'\bg_SpecConstants\b', '::_batch_spec', entry_body)
    elif fc0_var:
        fc_re = re.compile(rf'(?<!\w){re.escape(fc0_var)}(?!\w)')
        before = fc_re.sub('::_batch_fc0', before)
        entry_body = fc_re.sub('::_batch_fc0', entry_body)

    local_types = set(re.findall(r'\b(?:struct|enum(?:\s+class)?|using)\s+([A-Za-z_]\w*)\b', before))
    if local_types:
        ty_re = re.compile(r'(?<!::)\b(' + '|'.join(re.escape(t) for t in sorted(local_types, key=len, reverse=True)) + r')\b')
        ret_ty_q = ty_re.sub(rf'{ns_name}::\1', ret_ty)
        params_q = ty_re.sub(rf'{ns_name}::\1', params)
    else:
        ret_ty_q = ret_ty
        params_q = params

    wrapped = (
        f'namespace {ns_name} {{\n'
        f'{before}\n'
        f'}} // namespace {ns_name}\n\n'
        f'{stage_kw}{ret_ty_q}{name_open}{params_q}{close_brace}\n'
        f'    using namespace {ns_name};\n'
        f'{entry_body}\n'
    )
    return wrapped, fc0_type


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

    metal_ver = subprocess.run([*metal_bin, '--version'], capture_output=True, text=True).stdout.strip()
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

    supports_early_z = False
    probe_src.write_text(
        '#include <metal_stdlib>\nusing namespace metal;\n'
        '[[early_fragment_tests]]\nfragment float4 _pf() { return float4(1.0); }\n',
        encoding='utf-8',
    )
    r_ez = subprocess.run(
        [*metal_bin, f'-std={best_std}', '-mios-version-min=18.0',
         opt_flag, '-c', str(probe_src), '-o', str(probe_air)],
        capture_output=True, text=True,
    )
    if r_ez.returncode == 0:
        supports_early_z = True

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
        f'invariant={int(supports_invariant)} earlyZ={int(supports_early_z)} strict={strict_math or ["default"]} '
        f'fast={fast_math or ["default"]} | sc_extra={extra_sc_flags}',
        flush=True,
    )
    return metal_cmd_strict, metal_cmd_fast, best_msl_ver, extra_sc_flags, metal_ver, supports_invariant, supports_early_z


def translate_one_shader(task):
    """Phase 1 worker: SPIR-V -> safe spirv-opt + real FP16 (r2h) -> normalized MSL text."""
    (
        spv_path, work_dir, spirv_cross, spirv_opt_bin,
        fp16_opt_flags, msl_ver, extra_sc_flags,
        supports_invariant, supports_early_z, fast_math_ps_mode, fast_mask, fp16_ps_mode, overrides_dir,
    ) = task
    spv_path = Path(spv_path)
    work_dir = Path(work_dir)
    stem = spv_path.stem
    fn_name = sanitize_fn_name(stem)

    spv_bytes = spv_path.read_bytes()
    stage = detect_spirv_stage(spv_bytes)
    if stage not in ('vert', 'frag'):
        return (stem, fn_name, stage, None, None, False, None, None)

    override_used = False
    msl_override = None
    if overrides_dir:
        od = Path(overrides_dir)
        for cand in (od / f'{fn_name}.metal', od / f'{stem}.metal'):
            if cand.is_file():
                msl_override = cand.read_text(encoding='utf-8')
                override_used = True
                break

    def run_spirv_cross(src_spv: Path, target_fn: str = fn_name):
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
            '--rename-entry-point', 'main', target_fn, stage,
        ]
        if stage == 'vert':
            cmd.append('--flip-vert-y')
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0 and extra_sc_flags:
            res = subprocess.run([c for c in cmd if c not in extra_sc_flags], capture_output=True, text=True)
        if res.returncode != 0:
            return None, None, f'spirv-cross failed: {res.stderr.strip()}'
        try:
            msl_s, inf = normalize_entry_point_buffers(res.stdout, target_fn)
        except Exception as exc:
            return None, None, f'normalize failed: {exc}'
        return msl_s, inf, None

    if override_used and msl_override is not None:
        msl_fp32 = msl_override
        info = {'sets': [], 'push_rewritten': False, 'aux_buffers': [], 'override': True}
    else:
        msl_fp32, info, err = run_spirv_cross(spv_path)
        if err:
            return (stem, fn_name, stage, None, None, False, err, info)

    inv_applied = False
    if stage == 'vert' and supports_invariant:
        msl_fp32, inv_applied = inject_invariant_position(msl_fp32)

    use_fast = False
    fm_reason = 'vs' if stage == 'vert' else 'off'
    if stage == 'frag' and not override_used:
        use_fast, fm_reason = is_safe_fast_math_ps(msl_fp32, stem, fast_math_ps_mode, fast_mask)
    elif override_used and stage == 'frag' and '/* STRICT_MATH */' not in msl_fp32:
        use_fast, fm_reason = True, 'override'

    has_sroa, has_ssa, has_r2h, has_simp, has_dce, has_comb, spv_opt_env = fp16_opt_flags
    spv_optimized = False
    fp16_tier = 0
    fp16_diag = 'skip'
    fp16_err_sample = ''
    msl_orig_fp32 = msl_fp32
    info_orig = info
    msl_final = msl_fp32
    msl_fallback = None

    # v25.6 Z-FIGHTING FIX: Keep all 1,513 Vertex Shaders 100% bit-exact from original SPIR-V
    # (no spirv-opt reordering on VS, strictly -fno-fast-math + [[position, invariant]]).
    vs_spv_opt = False

    # v23.10 SHADOW-FIX: Safe SSA+DCE+combine pass on ALL safe color-PS (reduces register pressure even in FP32!)
    # followed by real UV-safe FP16 promotion via --convert-relaxed-to-half -> native MSL half4.
    is_safe_color_ps = (
        stage == 'frag' and not override_used
        and not _FP16_FORBID_PAT.search(msl_fp32)
        and not _SCALAR_COLOR_OUT_PAT.search(msl_fp32)
        and not has_shadow_depth_cmp(msl_fp32)
    )
    if is_safe_color_ps and spirv_opt_bin:
        ssa_spv = work_dir / f'{fn_name}_ssa.spv'
        opt_passes: list[str] = []
        if has_sroa:
            opt_passes.append('--scalar-replacement=100')
        if has_ssa:
            opt_passes.append('--ssa-rewrite')
        if has_comb:
            opt_passes.append('--combine-access-chains')
        if has_simp:
            opt_passes.append('--simplify-instructions')
        if has_dce:
            opt_passes.append('--eliminate-dead-code-aggressive')

        base_spv_for_fp16 = spv_bytes
        if opt_passes:
            r_ssa = subprocess.run(
                [spirv_opt_bin, *spv_opt_env, *opt_passes, str(spv_path), '-o', str(ssa_spv)],
                capture_output=True, text=True,
            )
            if (r_ssa.returncode != 0 or not ssa_spv.is_file()) and has_ssa:
                r_ssa = subprocess.run(
                    [spirv_opt_bin, *spv_opt_env, '--ssa-rewrite', str(spv_path), '-o', str(ssa_spv)],
                    capture_output=True, text=True,
                )
            if r_ssa.returncode == 0 and ssa_spv.is_file():
                base_spv_for_fp16 = ssa_spv.read_bytes()
                msl_opt, info_opt, err_opt = run_spirv_cross(ssa_spv)
                if err_opt is None and msl_opt:
                    msl_fp32 = msl_opt
                    msl_final = msl_opt
                    info = info_opt
                    spv_optimized = True
                    # Re-check shadow/depth safety AFTER SSA rewrite reveals direct sample->compare chains
                    if use_fast:
                        use_fast, fm_reason = is_safe_fast_math_ps(msl_fp32, stem, fast_math_ps_mode, fast_mask)
            else:
                fp16_diag = 'ssa_fail'
                fp16_err_sample = (r_ssa.stderr or '').strip()[:160]
            ssa_spv.unlink(missing_ok=True)

        post_ssa_safe_fp16 = (
            not _FP16_FORBID_PAT.search(msl_fp32)
            and not has_shadow_depth_cmp(msl_fp32)
        )
        if not post_ssa_safe_fp16 and spv_optimized:
            # SSA revealed a shadow/depth comparison: revert to untouched upstream FP32 MSL
            msl_fp32 = msl_orig_fp32
            msl_final = msl_orig_fp32
            info = info_orig
            spv_optimized = False
            fp16_diag = 'shadow_revert'
        if post_ssa_safe_fp16 and fp16_ps_mode != 'off' and has_r2h:
            f4_c = msl_fp32.count('float4 ')
            smp_c = msl_fp32.count('.sample(') + msl_fp32.count('.read(')
            want_full = (
                (fp16_ps_mode == 'all')
                or (fp16_ps_mode == 'heavy' and f4_c >= 40 and smp_c >= 3)
                or (fp16_ps_mode == 'medium' and f4_c >= 14 and smp_c >= 1)
            )
            if want_full:
                dec_spv_b, dec_n, alu_n = inject_spirv_relaxed_precision(base_spv_for_fp16, tier='full')
                if alu_n < 4:
                    if fp16_diag == 'skip':
                        fp16_diag = f'dec_alu_low({alu_n})'
                else:
                    tmp_spv = work_dir / f'{fn_name}_rp.spv'
                    f16_spv = work_dir / f'{fn_name}_f16.spv'
                    tmp_spv.write_bytes(dec_spv_b)
                    r2h_cmd = [spirv_opt_bin, *spv_opt_env, '--convert-relaxed-to-half']
                    if has_simp:
                        r2h_cmd.append('--simplify-instructions')
                    if has_dce:
                        r2h_cmd.append('--eliminate-dead-code-aggressive')
                    r2h_cmd.extend([str(tmp_spv), '-o', str(f16_spv)])
                    r_f16 = subprocess.run(r2h_cmd, capture_output=True, text=True)
                    if r_f16.returncode != 0 or not f16_spv.is_file():
                        r_f16 = subprocess.run(
                            [spirv_opt_bin, '--skip-validation', '--convert-relaxed-to-half', str(tmp_spv), '-o', str(f16_spv)],
                            capture_output=True, text=True,
                        )
                    tmp_spv.unlink(missing_ok=True)
                    if r_f16.returncode == 0 and f16_spv.is_file():
                        msl_f16, info_f16, err_f16 = run_spirv_cross(f16_spv)
                        f16_spv.unlink(missing_ok=True)
                        if err_f16 is not None or not msl_f16:
                            fp16_diag = 'sc_fail'
                            fp16_err_sample = (err_f16 or '')[:160]
                        else:
                            half_hits = (
                                msl_f16.count('half4 ') + msl_f16.count('half3 ')
                                + msl_f16.count('half2 ') + msl_f16.count('half ')
                            )
                            if half_hits >= 1:
                                msl_fallback = msl_fp32
                                msl_final = msl_f16
                                info = info_f16
                                fp16_tier = 2
                                fp16_diag = 'ok_r2h'
                            else:
                                fp16_diag = f'r2h_half_low({half_hits})'
                    else:
                        f16_spv.unlink(missing_ok=True)
                        fp16_diag = 'r2h_fail'
                        fp16_err_sample = (r_f16.stderr or '').strip()[:160]

    early_z_applied = False
    if stage == 'frag' and supports_early_z and not override_used:
        msl_final, early_z_applied = inject_early_fragment_tests(msl_final, fn_name)
        if msl_fallback is not None:
            msl_fallback, _ = inject_early_fragment_tests(msl_fallback, fn_name)

    const_ptr_applied = False
    if not override_used:
        msl_const, did_const = promote_ro_device_to_constant(msl_final)
        if did_const:
            if msl_fallback is None:
                msl_fallback = msl_final
            msl_final = msl_const
            const_ptr_applied = True

    inst_applied = False
    vs_cse_dups = 0
    if stage == 'vert' and not override_used:
        orig_vs_fn = fn_name
        msl_inst, inst_fn, did_inst = inject_vs_instancing(msl_final, orig_vs_fn)
        if did_inst:
            fb_src = msl_fallback if msl_fallback is not None else msl_final
            msl_fb_inst, _, ok_fb_inst = inject_vs_instancing(fb_src, orig_vs_fn)
            msl_fallback = msl_fb_inst if ok_fb_inst else msl_inst
            msl_final = msl_inst
            fn_name = inst_fn
            inst_applied = True
        msl_vcse, vs_cse_dups = _cse_vs_constants(msl_final)
        if vs_cse_dups > 0:
            if msl_fallback is None:
                msl_fallback = msl_final
            msl_final = msl_vcse

    # v25.1 Global MSL Peephole Optimizer on color-safe fast-math PS (fixes INF clamps, half4 color(0) out, max(x,x))
    if stage == 'frag' and use_fast and not override_used:
        msl_peep = optimize_msl_ps_peephole(msl_final, promote_half4_out=True, promote_half_tex=True)
        if msl_peep != msl_final:
            if msl_fallback is None:
                msl_fallback = msl_final
            msl_final = msl_peep

    # v25.1 True Hardware Early-Z Opaque Specialization (`msl_ps_XXXX_ez`):
    # Works directly on MSL for BOTH generated PS and shader_overrides/ (~1,780+ PS)!
    ez_variant = None
    if stage == 'frag' and supports_early_z and not early_z_applied:
        ez_override_src = None
        if overrides_dir:
            ez_ov_p = Path(overrides_dir) / f'{fn_name}_ez.metal'
            if ez_ov_p.is_file():
                ez_override_src = ez_ov_p.read_text(encoding='utf-8')
        if ez_override_src is not None:
            ez_variant = (stem + '_ez', fn_name + '_ez', ez_override_src, None)
            early_z_applied = True
        else:
            res_ez = generate_opaque_ez_variant(msl_final, fn_name)
            if res_ez is not None:
                ez_fn, msl_ez_tagged = res_ez
                msl_ez_fb = None
                if msl_fallback is not None:
                    res_ez_fb = generate_opaque_ez_variant(msl_fallback, fn_name)
                    if res_ez_fb is not None:
                        msl_ez_fb = res_ez_fb[1]
                ez_variant = (stem + '_ez', ez_fn, msl_ez_tagged, msl_ez_fb)
                early_z_applied = True

    # v25.4 Automatic Early-Discard Hoisting (runs AFTER _ez so opaque _ez keeps [[early_fragment_tests]]
    # while alpha-test foliage spec2 discards transparent pixels right after param_var_oC0.w is computed!)
    early_disc_applied = False
    if stage == 'frag' and use_fast and not override_used:
        msl_ed, did_ed = _hoist_early_discard(msl_final)
        if did_ed:
            if msl_fallback is None:
                msl_fallback = msl_final
            msl_final = msl_ed
            early_disc_applied = True

    sig_line = ''
    for line in msl_final.splitlines():
        if fn_name in line and ('vertex ' in line or 'fragment ' in line):
            sig_line = line.strip()
            break
    set_structs = re.findall(r'struct\s+spvDescriptorSet(?:Buffer)?\d+[\s\S]*?\};', msl_final)
    samples_cnt = msl_final.count('.sample(') + msl_final.count('.read(') if stage == 'frag' else 0
    has_disc = ('discard_fragment(' in msl_final) if stage == 'frag' else False
    f4_cnt = msl_final.count('float4 ') if stage == 'frag' else 0
    h4_cnt = (msl_final.count('half4 ') + msl_final.count('half3 ') + msl_final.count('half2 ')) if stage == 'frag' else 0

    meta = {
        'info': info, 'sig': sig_line, 'structs': set_structs,
        'opt': spv_optimized, 'vs_opt': vs_spv_opt, 'vs_cse': vs_cse_dups, 'early_disc': early_disc_applied, 'inv': inv_applied, 'inst': inst_applied, 'early_z': early_z_applied, 'const_ptr': const_ptr_applied, 'fast': use_fast, 'ovr': override_used,
        'fp16': fp16_tier, 'fm_reason': fm_reason, 'fp16_diag': fp16_diag, 'fp16_err': fp16_err_sample,
        'samples': samples_cnt, 'disc': has_disc, 'f4': f4_cnt, 'h4': h4_cnt,
        'ez_variant': ez_variant,
        'msl_orig': msl_orig_fp32,
    }
    return (stem, fn_name, stage, msl_final, msl_fallback, use_fast, None, meta)


def _compile_solo_msl(work_dir: Path, fn_name: str, msl_src: str, msl_fallback: str | None,
                      cmd: list[str]) -> tuple[str | None, bool, str | None]:
    """Compiles a single shader; if FP16 fails Metal compilation, falls back cleanly to FP32."""
    mp = work_dir / f'{fn_name}.metal'
    ap = work_dir / f'{fn_name}.air'
    mp.write_text(msl_src, encoding='utf-8')
    r = subprocess.run([*cmd, '-c', str(mp), '-o', str(ap)], capture_output=True, text=True)
    if r.returncode == 0:
        return str(ap), False, None
    if 'const constant ' in msl_src:
        no_cp = msl_src.replace('const constant ', 'const device ')
        mp.write_text(no_cp, encoding='utf-8')
        r_cp = subprocess.run([*cmd, '-c', str(mp), '-o', str(ap)], capture_output=True, text=True)
        if r_cp.returncode == 0:
            print(f'[METAL][WARN][constPtr_fb] {fn_name}: {r.stderr.splitlines()[0][:140] if r.stderr else "err"}', flush=True)
            return str(ap), False, None
    if '[[early_fragment_tests]]' in msl_src:
        stripped = msl_src.replace('[[early_fragment_tests]]\n', '').replace('[[early_fragment_tests]] ', '')
        mp.write_text(stripped, encoding='utf-8')
        r_ez = subprocess.run([*cmd, '-c', str(mp), '-o', str(ap)], capture_output=True, text=True)
        if r_ez.returncode == 0:
            return str(ap), False, None
    if msl_fallback is not None:
        fb_clean = msl_fallback.replace('[[early_fragment_tests]]\n', '').replace('[[early_fragment_tests]] ', '')
        mp.write_text(fb_clean, encoding='utf-8')
        r2 = subprocess.run([*cmd, '-c', str(mp), '-o', str(ap)], capture_output=True, text=True)
        if r2.returncode == 0:
            return str(ap), True, None
        return None, True, r2.stderr.strip()
    if '[[position, invariant]]' in msl_src:
        mp.write_text(msl_src.replace('[[position, invariant]]', '[[position]]'), encoding='utf-8')
        r3 = subprocess.run([*cmd, '-c', str(mp), '-o', str(ap)], capture_output=True, text=True)
        if r3.returncode == 0:
            return str(ap), False, None
    return None, False, r.stderr.strip()


def compile_batch_task(task):
    """Phase 2 worker: compiles a batch of up to 48 namespace-isolated shaders into a single .air.
    Supports shared file-scope [[function_constant(0)]] and automatic solo fallback."""
    batch_name, items, work_dir, cmd, fc0_type = task
    work_dir = Path(work_dir)
    if fc0_type == 'uint':
        fc_decl = (
            'constant uint _batch_fc0 [[function_constant(0)]];\n'
            'constant uint _batch_spec = is_function_constant_defined(_batch_fc0) ? _batch_fc0 : 0u;\n'
            'constant uint _batch_spec_at = (_batch_spec & 2u);\n'
            'constant uint _batch_spec_a2c = (_batch_spec & 8u);\n\n'
        )
    elif fc0_type:
        fc_decl = f'constant {fc0_type} _batch_fc0 [[function_constant(0)]];\n\n'
    else:
        fc_decl = ''
    header = (
        '#pragma clang diagnostic ignored "-Wmissing-prototypes"\n'
        '#pragma clang diagnostic ignored "-Wunused-variable"\n'
        '#include <metal_stdlib>\n'
        '#include <simd/simd.h>\n'
        'using namespace metal;\n\n'
        + fc_decl
    )
    if len(items) == 1 and items[0][4] is None:
        stem, fn_name, msl_src, msl_fb, _ = items[0]
        ap, fell_fp32, err = _compile_solo_msl(work_dir, fn_name, msl_src, msl_fb, cmd)
        if err:
            return ([], [f'{stem}: metal compile failed: {err}'], 0, int(fell_fp32), 1)
        return ([ap], [], 0, int(fell_fp32), 1)

    batch_src = header + '\n'.join(it[4] for it in items)
    bp = work_dir / f'{batch_name}.metal'
    ap = work_dir / f'{batch_name}.air'
    bp.write_text(batch_src, encoding='utf-8')
    r = subprocess.run([*cmd, '-c', str(bp), '-o', str(ap)], capture_output=True, text=True)
    if r.returncode == 0:
        return ([str(ap)], [], 1, 0, 0)

    # Automatic zero-regression fallback: compile each shader in this batch solo
    airs = []
    errs = []
    fp16_fallbacks = 0
    for stem, fn_name, msl_src, msl_fb, _ in items:
        solo_ap, fell_fp32, err = _compile_solo_msl(work_dir, fn_name, msl_src, msl_fb, cmd)
        if fell_fp32:
            fp16_fallbacks += 1
        if err:
            errs.append(f'{stem}: metal compile failed: {err}')
        elif solo_ap:
            airs.append(solo_ap)
    return (airs, errs, 0, fp16_fallbacks, len(items))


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
    subprocess.run([*metal_ar_bin, 'rcs', str(ar_abs), *names], cwd=run_cwd, check=True)
    print(f'[METAL][TIME] pack_metalar ({len(air_files)} .air): {time.monotonic() - t0:.1f}s', flush=True)


def link_metallib_from_archive(game_ar: Path, passes_air: Path, work_dir: Path, out_lib: Path,
                               metallib_bin: list[str], metal_ar_bin: list[str]):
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
                        help='Legacy flag (safe SSA+DCE spirv-opt on color-PS is now automatic in v23.9)')
    parser.add_argument('--fast-math-ps', choices=('safe', 'strict', 'off', 'all'), default='safe')
    parser.add_argument('--fp16-ps', choices=('heavy', 'medium', 'all', 'off'), default='all')
    parser.add_argument('--overrides-dir', type=Path, default=None)
    parser.add_argument('--dump-shaders', type=str, default='',
                        help='Export translated .metal sources: top20, konoha, or comma-separated names')
    parser.add_argument('--dump-dir', type=Path, default=None)
    parser.add_argument('--dump-only', action='store_true',
                        help='Only translate and dump requested .metal shaders without compiling metallib')
    parser.add_argument('--batch-size', type=int, default=48,
                        help='Shaders per namespace-isolated .metal TU (cuts metallib link 40x)')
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
    spv_opt_ver = 'none'
    has_sroa = has_ssa = has_r2h = has_simp = has_dce = has_comb = False
    if spirv_opt_bin:
        spv_opt_ver = subprocess.run([spirv_opt_bin, '--version'], capture_output=True, text=True).stdout.strip()
        opt_help = subprocess.run([spirv_opt_bin, '--help'], capture_output=True, text=True).stdout
        has_sroa = '--scalar-replacement' in opt_help
        has_ssa = '--ssa-rewrite' in opt_help
        has_r2h = '--convert-relaxed-to-half' in opt_help
        has_simp = '--simplify-instructions' in opt_help
        has_dce = '--eliminate-dead-code-aggressive' in opt_help
        has_comb = '--combine-access-chains' in opt_help

    metal_bin = resolve_metal_tool('metal')
    metal_ar_bin = resolve_metal_tool('metal-ar')
    metallib_bin = resolve_metal_tool('metallib')

    dump_top_n, dump_wanted = parse_dump_spec(args.dump_shaders)
    want_dump = bool(args.dump_dir) and (dump_top_n > 0 or bool(dump_wanted))
    spv_files = sorted(args.spv_dir.glob('*.spv')) if args.spv_dir.is_dir() else []
    if spv_files:
        save_spv_backup(spv_files, args.store)
    elif want_dump:
        spv_files = extract_spv_from_backup(args.store, args.work, dump_wanted, need_all=(dump_top_n > 0))
        if spv_files:
            print(f'[METAL][DUMP] Restored {len(spv_files)} .spv file(s) from shader-store spv_backup.zip', flush=True)
    sample_spv = spv_files[0] if spv_files else None
    spv_opt_env = detect_spirv_opt_target_flags(spirv_opt_bin, sample_spv, args.work, has_ssa)
    fp16_opt_flags = (has_sroa, has_ssa, has_r2h, has_simp, has_dce, has_comb, spv_opt_env)
    fast_mask = os.environ.get('NARUTO_FAST_MASK', '').strip()
    overrides_dir = args.overrides_dir if (args.overrides_dir and args.overrides_dir.is_dir()) else None
    print(
        f'[METAL] v25.11 IDEAL-720P FP32-SHADOW-V2+NAN-SAFE-SFU+FULL-EARLY-DISCARD+BIT-EXACT-VS+HALF4-REGS+PSC-CSE+26OVR spirv-cross: {spirv_cross} ({sc_ver}) | spirv-opt: {spirv_opt_bin or "NONE"} '
        f'(sroa={int(has_sroa)}, ssa={int(has_ssa)}, comb={int(has_comb)}, r2h={int(has_r2h)}, simp={int(has_simp)}, dce={int(has_dce)}, env={spv_opt_env}) '
        f'| fast_math_ps={args.fast_math_ps} fp16_ps={args.fp16_ps} batch={args.batch_size} mask={fast_mask or "none"}',
        flush=True,
    )

    (
        metal_cmd_strict, metal_cmd_fast, msl_ver, extra_sc_flags, metal_ver, supports_invariant, supports_early_z,
    ) = detect_metal_toolchain_flags(args.work, spirv_cross, metal_bin, sample_spv)

    if args.dump_only:
        if not want_dump:
            raise SystemExit('[METAL][DUMP][FATAL] --dump-only requires --dump-shaders and --dump-dir!')
        if not spv_files:
            raise SystemExit(
                '[METAL][DUMP][FATAL] No .spv files found in spv_dir or shader-store/spv_backup.zip! '
                'Run one normal v24.1 build first (you can set dump_shaders=konoha on that first build).'
            )
        target_spvs = spv_files if dump_top_n > 0 else [
            p for p in spv_files if stem_matches_wanted(p.stem, sanitize_fn_name(p.stem), dump_wanted)
        ]
        if not target_spvs:
            raise SystemExit(f'[METAL][DUMP][FATAL] None of {sorted(dump_wanted)} matched any .spv shader!')
        t_d0 = time.monotonic()
        dump_tasks = [
            (
                str(p), str(args.work), spirv_cross, spirv_opt_bin,
                fp16_opt_flags, msl_ver, extra_sc_flags,
                supports_invariant, supports_early_z, args.fast_math_ps, fast_mask, args.fp16_ps,
                str(overrides_dir) if overrides_dir else None,
            )
            for p in target_spvs
        ]
        dump_records = []
        with ProcessPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            for fut in as_completed([pool.submit(translate_one_shader, t) for t in dump_tasks]):
                stem, fn_name, stage, msl_src, msl_fb, use_fast, err, meta = fut.result()
                if err or not msl_src:
                    if err:
                        print(f'[METAL][DUMP][WARN] {stem}: {err}', flush=True)
                    continue
                tot_v4 = (meta.get('f4', 0) + meta.get('h4', 0)) if meta else 0
                score = (meta.get('samples', 0) * 10 + (25 if meta.get('disc') else 0) + tot_v4) if meta else 0
                ez_v = meta.get('ez_variant') if meta else None
                dump_records.append({
                    'stem': stem, 'fn_name': fn_name, 'stage': stage, 'score': score,
                    'samples': meta.get('samples', 0) if meta else 0,
                    'disc': meta.get('disc', False) if meta else False,
                    'f4': meta.get('f4', 0) if meta else 0,
                    'h4': meta.get('h4', 0) if meta else 0,
                    'fast': bool(use_fast),
                    'fp16': meta.get('fp16', 0) if meta else 0,
                    'msl_src': msl_src,
                    'ez_msl': ez_v[2] if ez_v else None,
                    'msl_orig': meta.get('msl_orig') if meta else None,
                })
        write_dumped_shaders(args.dump_dir, dump_records, dump_top_n, dump_wanted)
        print(f'[METAL][DUMP] Completed dump-only in {time.monotonic() - t_d0:.1f}s', flush=True)
        return

    script_bytes = Path(__file__).read_bytes()
    passes_bytes = args.passes_metal.read_bytes()

    h_tc = hashlib.sha256()
    h_tc.update(b'v25_11_ideal_720p_fp32shadowv2_nansafesfu_fullearlydisc_bitexactvs_h4regs_psccse_26ovr')
    h_tc.update(f'ssa={int(has_ssa)}|r2h={int(has_r2h)}|simp={int(has_simp)}|dce={int(has_dce)}|b={args.batch_size}'.encode())
    h_tc.update(script_bytes)
    h_tc.update(metal_ver.encode())
    h_tc.update(sc_ver.encode())
    h_tc.update(spv_opt_ver.encode())
    h_tc.update(' '.join(metal_cmd_strict).encode())
    h_tc.update(' '.join(metal_cmd_fast).encode())
    h_tc.update(msl_ver.encode())
    h_tc.update(' '.join(extra_sc_flags).encode())
    h_tc.update(f'inv={int(supports_invariant)}|ez={int(supports_early_z)}|fm={args.fast_math_ps}|fp16={args.fp16_ps}|mask={fast_mask}'.encode())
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

    def run_targeted_dump_if_needed():
        if not want_dump or not spv_files:
            return
        target_spvs = spv_files if dump_top_n > 0 else [
            p for p in spv_files if stem_matches_wanted(p.stem, sanitize_fn_name(p.stem), dump_wanted)
        ]
        if not target_spvs:
            print(f'[METAL][DUMP][WARN] No shaders matched {sorted(dump_wanted)}', flush=True)
            return
        dtasks = [
            (
                str(p), str(args.work), spirv_cross, spirv_opt_bin,
                fp16_opt_flags, msl_ver, extra_sc_flags,
                supports_invariant, supports_early_z, args.fast_math_ps, fast_mask, args.fp16_ps,
                str(overrides_dir) if overrides_dir else None,
            )
            for p in target_spvs
        ]
        drecs = []
        with ProcessPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            for fut in as_completed([pool.submit(translate_one_shader, t) for t in dtasks]):
                stem, fn_name, stage, msl_src, msl_fb, use_fast, err, meta = fut.result()
                if err or not msl_src:
                    continue
                tot_v4 = (meta.get('f4', 0) + meta.get('h4', 0)) if meta else 0
                score = (meta.get('samples', 0) * 10 + (25 if meta.get('disc') else 0) + tot_v4) if meta else 0
                ez_v = meta.get('ez_variant') if meta else None
                drecs.append({
                    'stem': stem, 'fn_name': fn_name, 'stage': stage, 'score': score,
                    'samples': meta.get('samples', 0) if meta else 0,
                    'disc': meta.get('disc', False) if meta else False,
                    'f4': meta.get('f4', 0) if meta else 0,
                    'h4': meta.get('h4', 0) if meta else 0,
                    'fast': bool(use_fast),
                    'fp16': meta.get('fp16', 0) if meta else 0,
                    'msl_src': msl_src,
                    'ez_msl': ez_v[2] if ez_v else None,
                    'msl_orig': meta.get('msl_orig') if meta else None,
                })
        write_dumped_shaders(args.dump_dir, drecs, dump_top_n, dump_wanted)

    cached = (args.store / f'NarutoShaders-{full_sig}.metallib') if args.store else None
    if cached and cached.is_file() and game_ar_cache and game_ar_cache.is_file():
        args.out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(cached, args.out)
        print(f'[METAL][CACHE] Reused {cached.name} ({args.out.stat().st_size / 1024:.1f} KB)', flush=True)
        run_targeted_dump_if_needed()
        return

    passes_air = args.work / 'naruto_passes.air'
    subprocess.run([*metal_cmd_fast, '-c', str(args.passes_metal), '-o', str(passes_air)], check=True)

    game_ar_work = args.work / 'game_shaders.metalar'
    game_ar_sig_file = (args.store / f'game_shaders-{tc_sig}.sig') if args.store else None
    if game_ar_cache and game_ar_cache.is_file() and game_ar_sig_file and game_ar_sig_file.is_file() \
            and game_ar_sig_file.read_text().strip() == game_sig:
        print(f'[METAL][FAST-RELINK] Game shaders unchanged ({game_sig}), relinking with fresh {args.passes_metal.name}', flush=True)
        shutil.copy2(game_ar_cache, game_ar_work)
        run_targeted_dump_if_needed()
        game_count = -1
    else:
        t_phase1 = time.monotonic()
        tasks1 = [
            (
                str(p), str(args.work), spirv_cross, spirv_opt_bin,
                fp16_opt_flags, msl_ver, extra_sc_flags,
                supports_invariant, supports_early_z, args.fast_math_ps, fast_mask, args.fp16_ps,
                str(overrides_dir) if overrides_dir else None,
            )
            for p in spv_files
        ]
        errors = []
        translated_strict = []
        translated_fast = []
        aux_hits = opt_hits = vs_opt_hits = vs_cse_hits = ed_hits = inv_hits = inst_hits = ez_hits = const_ptr_hits = fast_hits = fp16_full_hits = ovr_hits = 0
        vs_count = ps_count = 0
        vs_samples = []
        ps_samples = []
        heavy_ps = []
        dump_records = []
        fm_reasons = Counter()
        fp16_diags = Counter()
        fp16_err_samples: list[str] = []

        with ProcessPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            futs = [pool.submit(translate_one_shader, t) for t in tasks1]
            for fut in as_completed(futs):
                stem, fn_name, stage, msl_src, msl_fb, use_fast, err, meta = fut.result()
                if err:
                    errors.append(f'{stem} ({stage}): {err}')
                    continue
                if not msl_src:
                    continue
                target_list = translated_fast if use_fast else translated_strict
                target_list.append((stem, fn_name, msl_src, msl_fb))
                if meta and meta.get('ez_variant'):
                    target_list.append(meta['ez_variant'])
                if want_dump:
                    tot_v4_d = (meta.get('f4', 0) + meta.get('h4', 0)) if meta else 0
                    score_d = (meta.get('samples', 0) * 10 + (25 if meta.get('disc') else 0) + tot_v4_d) if meta else 0
                    ez_v_d = meta.get('ez_variant') if meta else None
                    dump_records.append({
                        'stem': stem, 'fn_name': fn_name, 'stage': stage, 'score': score_d,
                        'samples': meta.get('samples', 0) if meta else 0,
                        'disc': meta.get('disc', False) if meta else False,
                        'f4': meta.get('f4', 0) if meta else 0,
                        'h4': meta.get('h4', 0) if meta else 0,
                        'fast': bool(use_fast),
                        'fp16': meta.get('fp16', 0) if meta else 0,
                        'msl_src': msl_src,
                        'ez_msl': ez_v_d[2] if ez_v_d else None,
                        'msl_orig': meta.get('msl_orig') if meta else None,
                    })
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
                    if meta.get('vs_opt'):
                        vs_opt_hits += 1
                    vs_cse_hits += int(meta.get('vs_cse', 0))
                    if meta.get('early_disc'):
                        ed_hits += 1
                    if meta.get('inv'):
                        inv_hits += 1
                    if meta.get('inst'):
                        inst_hits += 1
                    if meta.get('early_z'):
                        ez_hits += 1
                    if meta.get('const_ptr'):
                        const_ptr_hits += 1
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
                    if meta.get('ovr'):
                        ovr_hits += 1
                    if meta['info'].get('aux_buffers'):
                        aux_hits += 1
                    has_sets = bool(meta['info'].get('sets'))
                    if stage == 'vert' and (len(vs_samples) < 2 or (has_sets and not any(x[2].get('sets') for x in vs_samples))):
                        entry = (stem, meta['sig'], meta['info'], meta.get('structs') or [])
                        if len(vs_samples) >= 2:
                            vs_samples[-1] = entry
                        else:
                            vs_samples.append(entry)
                    elif stage == 'frag' and (len(ps_samples) < 2 or (has_sets and not any(x[2].get('sets') for x in ps_samples))):
                        entry = (stem, meta['sig'], meta['info'], meta.get('structs') or [])
                        if len(ps_samples) >= 2:
                            ps_samples[-1] = entry
                        else:
                            ps_samples.append(entry)

        if want_dump and dump_records:
            write_dumped_shaders(args.dump_dir, dump_records, dump_top_n, dump_wanted)
        if errors:
            print(f'[METAL][FATAL] {len(errors)}/{len(spv_files)} shaders failed translation:', flush=True)
            for e in errors[:20]:
                print('  ', e, flush=True)
            raise SystemExit(1)

        t_p1_s = time.monotonic() - t_phase1
        t_phase2 = time.monotonic()

        # Phase 2: Build namespace-isolated batches (strict & fast kept strictly separate!)
        batch_size = max(1, args.batch_size)
        tasks2 = []
        def enqueue_group(items_list, prefix: str, cmd: list[str]):
            items_list.sort(key=lambda x: x[0])
            buckets: dict[str | None, list] = {}
            bidx_map: dict[str | None, int] = {}
            for stem, fn_name, msl_src, msl_fb in items_list:
                fc_guess = None
                if batch_size > 1:
                    fcs = _FC_ATTR_PAT.findall(msl_src)
                    if fcs == ['0']:
                        m_fc = _FC0_DECL_PAT.search(msl_src)
                        fc_guess = m_fc.group(1) if m_fc else '__solo__'
                    elif fcs:
                        fc_guess = '__solo__'
                cur = buckets.get(fc_guess, [])
                bidx = bidx_map.get(fc_guess, 0)
                tag = fc_guess or 'nofc'
                ns = f'_s_{prefix}_{tag}_{bidx}_{len(cur)}'
                wrapped, fc0_ty = prepare_shader_for_batch(msl_src, fn_name, ns) if (batch_size > 1 and fc_guess != '__solo__') else (None, None)
                if wrapped is None:
                    tasks2.append((f'solo_{fn_name}', [(stem, fn_name, msl_src, msl_fb, None)], str(args.work), cmd, None))
                else:
                    cur = buckets.setdefault(fc0_ty, [])
                    cur.append((stem, fn_name, msl_src, msl_fb, wrapped))
                    if len(cur) >= batch_size:
                        tasks2.append((f'batch_{prefix}_{fc0_ty or "nofc"}_{bidx:03d}', cur, str(args.work), cmd, fc0_ty))
                        buckets[fc0_ty] = []
                        bidx_map[fc0_ty] = bidx + 1
            for fc0_ty, cur in buckets.items():
                if cur:
                    bidx = bidx_map.get(fc0_ty, 0)
                    tasks2.append((f'batch_{prefix}_{fc0_ty or "nofc"}_{bidx:03d}', cur, str(args.work), cmd, fc0_ty))

        enqueue_group(translated_strict, 'strict', metal_cmd_strict)
        enqueue_group(translated_fast, 'fast', metal_cmd_fast)

        game_airs = []
        batches_ok = 0
        solo_compiled = 0
        fp16_metal_fb = 0
        with ProcessPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            futs2 = [pool.submit(compile_batch_task, t) for t in tasks2]
            for fut in as_completed(futs2):
                airs, errs, b_ok, fb_fp32, n_solo = fut.result()
                game_airs.extend(airs)
                errors.extend(errs)
                batches_ok += b_ok
                fp16_metal_fb += fb_fp32
                solo_compiled += n_solo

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
            print(f'[METAL][FATAL] {len(errors)} shader(s) failed metal compile:', flush=True)
            for e in errors[:20]:
                print('  ', e, flush=True)
            raise SystemExit(1)

        t_p2_s = time.monotonic() - t_phase2
        game_count = vs_count + ps_count
        eff_fp16 = max(0, fp16_full_hits - fp16_metal_fb)
        print(
            f'[METAL][V25.11] Built {game_count} shaders (+{ez_hits} _ez) into {len(game_airs)} .air TU(s) '
            f'(translate={t_p1_s:.1f}s, metal={t_p2_s:.1f}s, batches_ok={batches_ok}, solo={solo_compiled}) | '
            f'VS={vs_count} invariant={inv_hits} inst={inst_hits} vsOpt={vs_opt_hits} vsCse={vs_cse_hits}, PS={ps_count} earlyZ={ez_hits} earlyDisc={ed_hits} constPtr={const_ptr_hits} fastMath={fast_hits} strict={ps_count - fast_hits}, '
            f'fp16Full={eff_fp16}(metal_fb={fp16_metal_fb}), spvOptColor={opt_hits}, overrides={ovr_hits}',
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
        if game_ar_cache:
            shutil.copy2(args.out, args.store / f'NarutoShaders-{game_ar_cache.stem}-{passes_sig}.metallib')


if __name__ == '__main__':
    main()
