#include <metal_stdlib>
using namespace metal;

struct FullscreenOut {
    float4 position [[position]];
};

vertex FullscreenOut naruto_pass_fullscreen_vs(uint vid [[vertex_id]]) {
    FullscreenOut out;
    float2 uv = float2((vid << 1) & 2, vid & 2);
    out.position = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
    out.position.y = -out.position.y;
    return out;
}

struct ClearDepthParams {
    float depth;
};

vertex FullscreenOut naruto_clear_vs(uint vid [[vertex_id]], constant ClearDepthParams& p [[buffer(0)]]) {
    FullscreenOut out;
    float2 uv = float2((vid << 1) & 2, vid & 2);
    out.position = float4(uv * 2.0f - 1.0f, p.depth, 1.0f);
    out.position.y = -out.position.y;
    return out;
}

fragment half4 naruto_clear_color_ps(constant float4& color [[buffer(0)]]) {
    return half4(color);
}

struct PresentParams {
    float2 origin;
    float2 extent;
    float2 src_origin;
    float2 src_extent;
    float2 inv_src_size;
    uint bypass_gamma;
    float cas_sharpness;
};

static inline half3 apply_gamma_ramp(half3 rgb, constant uint4* ramp) {
    uint3 idx = min(uint3(rint(saturate(rgb) * half(255.0h))), uint3(255u));
    return half3(half(ramp[idx.x].x), half(ramp[idx.y].y), half(ramp[idx.z].z)) * half(1.0h / 1023.0h);
}

// Ultra-light 5-tap Contrast Adaptive Sharpening (CAS) in native Apple10 FP16 (~0.12ms, 0 extra RTs)
static inline half3 apply_cas_5tap(texture2d<half> src, sampler s, float2 uv, float2 invSz, half sharpness) {
    half3 c = src.sample(s, uv).rgb;
    half3 n = src.sample(s, uv + float2(0.0f, -invSz.y)).rgb;
    half3 b = src.sample(s, uv + float2(0.0f,  invSz.y)).rgb;
    half3 w = src.sample(s, uv + float2(-invSz.x, 0.0f)).rgb;
    half3 e = src.sample(s, uv + float2( invSz.x, 0.0f)).rgb;

    half3 mn = min(c, min(min(n, b), min(w, e)));
    half3 mx = max(c, max(max(n, b), max(w, e)));

    // Adaptive sharpening weight from green-channel contrast (avoids ringing on hard edges)
    half amp = saturate(min(mn.g, half(1.0h) - mx.g) / max(mx.g, half(1e-4h)));
    amp = sqrt(amp);
    half peak = -half(1.0h) / mix(half(8.0h), half(5.0h), sharpness);
    half weight = amp * peak;

    half3 out_rgb = (c + (n + b + w + e) * weight) / (half(1.0h) + half(4.0h) * weight);
    return saturate(out_rgb);
}

fragment half4 naruto_present_ps(
    FullscreenOut in [[stage_in]],
    texture2d<half> source [[texture(0)]],
    constant uint4* ramp [[buffer(0)]],
    constant PresentParams& p [[buffer(1)]])
{
    float2 rel = in.position.xy - p.origin;
    if (rel.x < 0.0f || rel.y < 0.0f || rel.x >= p.extent.x || rel.y >= p.extent.y) {
        return half4(0.0h, 0.0h, 0.0h, 1.0h);
    }
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = p.src_origin + (rel / p.extent) * p.src_extent;
    half3 rgb = (p.cas_sharpness > 0.01f)
        ? apply_cas_5tap(source, s, uv, p.inv_src_size, half(p.cas_sharpness))
        : source.sample(s, uv).rgb;
    if (p.bypass_gamma == 0u) {
        rgb = apply_gamma_ramp(rgb, ramp);
    }
    return half4(rgb, 1.0h);
}

fragment half4 naruto_present_gamma_ps(
    FullscreenOut in [[stage_in]],
    texture2d<half> source [[texture(0)]],
    constant uint4* ramp [[buffer(0)]])
{
    uint2 coord = uint2(in.position.xy);
    half3 rgb = apply_gamma_ramp(source.read(coord, 0).rgb, ramp);
    return half4(rgb, 1.0h);
}

fragment half4 naruto_present_blit_ps(
    FullscreenOut in [[stage_in]],
    texture2d<half> source [[texture(0)]],
    constant PresentParams& p [[buffer(1)]])
{
    float2 rel = in.position.xy - p.origin;
    if (rel.x < 0.0f || rel.y < 0.0f || rel.x >= p.extent.x || rel.y >= p.extent.y) {
        return half4(0.0h, 0.0h, 0.0h, 1.0h);
    }
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = p.src_origin + (rel / p.extent) * p.src_extent;
    return half4(source.sample(s, uv).rgb, 1.0h);
}

struct ResolveParams {
    int sample_index;
    uint samples;
};

fragment float naruto_depth_resolve_ms_ps(
    FullscreenOut in [[stage_in]],
    depth2d_ms<float> source [[texture(0)]],
    constant ResolveParams& p [[buffer(0)]])
{
    uint2 coord = uint2(in.position.xy);
    if (p.sample_index >= 0) {
        return source.read(coord, uint(p.sample_index));
    }
    float d = source.read(coord, 0);
    for (uint i = 1; i < p.samples; ++i) {
        d = min(d, source.read(coord, i));
    }
    return d;
}

fragment float naruto_depth_resolve_single_ps(
    FullscreenOut in [[stage_in]],
    depth2d<float> source [[texture(0)]])
{
    return source.read(uint2(in.position.xy), 0);
}

fragment half4 naruto_sample_resolve_ps(
    FullscreenOut in [[stage_in]],
    texture2d_ms<half> source [[texture(0)]],
    constant ResolveParams& p [[buffer(0)]])
{
    uint2 coord = uint2(in.position.xy);
    if (p.sample_index >= 0) {
        return source.read(coord, uint(p.sample_index));
    }
    if (p.samples == 4u) {
        half4 s0 = source.read(coord, 0) + source.read(coord, 1);
        half4 s1 = source.read(coord, 2) + source.read(coord, 3);
        return (s0 + s1) * half(0.25h);
    }
    if (p.samples == 2u) {
        return (source.read(coord, 0) + source.read(coord, 1)) * half(0.5h);
    }
    half4 sum = source.read(coord, 0);
    for (uint i = 1; i < p.samples; ++i) {
        sum += source.read(coord, i);
    }
    return sum / half(max(p.samples, 1u));
}

struct UiVertexIn {
    float2 pos   [[attribute(0)]];
    float2 uv    [[attribute(1)]];
    half4  color [[attribute(2)]];
};

struct UiVarying {
    float4 position [[position]];
    float2 uv;
    half4  color;
};

vertex UiVarying naruto_ui_vs(
    UiVertexIn in [[stage_in]],
    constant float2& invSpace [[buffer(1)]])
{
    UiVarying out;
    out.position = float4(in.pos.x * invSpace.x * 2.0f - 1.0f,
                          1.0f - in.pos.y * invSpace.y * 2.0f,
                          0.0f, 1.0f);
    out.uv = in.uv;
    out.color = in.color;
    return out;
}

fragment half4 naruto_ui_ps(
    UiVarying in [[stage_in]],
    texture2d<half> tex [[texture(0)]],
    sampler smp [[sampler(0)]])
{
    return tex.sample(smp, in.uv) * in.color;
}

fragment half4 naruto_diag_null_ps() {
    return half4(0.5h, 0.5h, 0.5h, 1.0h);
}
