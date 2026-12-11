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

fragment float4 naruto_clear_color_ps(constant float4& color [[buffer(0)]]) {
    return color;
}

struct PresentParams {
    float2 origin;
    float2 scale;
    uint2 size;
    float2 extent;
};

static inline float3 apply_gamma_ramp(float3 rgb, constant uint4* ramp) {
    uint3 idx = uint3(rint(saturate(rgb) * 255.0f));
    return float3(float(ramp[idx.x].x), float(ramp[idx.y].y), float(ramp[idx.z].z)) * (1.0f / 1023.0f);
}

fragment float4 naruto_present_ps(
    FullscreenOut in [[stage_in]],
    texture2d<float> source [[texture(0)]],
    constant uint4* ramp [[buffer(0)]],
    constant PresentParams& p [[buffer(1)]])
{
    float2 rel = in.position.xy - p.origin;
    if (rel.x < 0.0f || rel.y < 0.0f || rel.x >= p.extent.x || rel.y >= p.extent.y) {
        return float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
    float2 src = rel * p.scale - 0.5f;
    float2 base = floor(src);
    float2 f = src - base;
    int2 maxC = int2(p.size) - int2(1, 1);
    int2 c0 = clamp(int2(base), int2(0, 0), maxC);
    int2 c1 = clamp(int2(base) + int2(1, 1), int2(0, 0), maxC);

    float3 s00 = apply_gamma_ramp(source.read(uint2(c0.x, c0.y), 0).rgb, ramp);
    float3 s10 = apply_gamma_ramp(source.read(uint2(c1.x, c0.y), 0).rgb, ramp);
    float3 s01 = apply_gamma_ramp(source.read(uint2(c0.x, c1.y), 0).rgb, ramp);
    float3 s11 = apply_gamma_ramp(source.read(uint2(c1.x, c1.y), 0).rgb, ramp);
    float3 top = mix(s00, s10, f.x);
    float3 bot = mix(s01, s11, f.x);
    return float4(mix(top, bot, f.y), 1.0f);
}

fragment float4 naruto_present_gamma_ps(
    FullscreenOut in [[stage_in]],
    texture2d<float> source [[texture(0)]],
    constant uint4* ramp [[buffer(0)]])
{
    uint2 coord = uint2(in.position.xy);
    float3 rgb = apply_gamma_ramp(source.read(coord, 0).rgb, ramp);
    return float4(rgb, 1.0f);
}

fragment float4 naruto_present_blit_ps(
    FullscreenOut in [[stage_in]],
    texture2d<float> source [[texture(0)]],
    constant PresentParams& p [[buffer(1)]])
{
    float2 rel = in.position.xy - p.origin;
    if (rel.x < 0.0f || rel.y < 0.0f || rel.x >= p.extent.x || rel.y >= p.extent.y) {
        return float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = rel / p.extent;
    return float4(source.sample(s, uv).rgb, 1.0f);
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

fragment float4 naruto_sample_resolve_ps(
    FullscreenOut in [[stage_in]],
    texture2d_ms<float> source [[texture(0)]],
    constant ResolveParams& p [[buffer(0)]])
{
    uint2 coord = uint2(in.position.xy);
    if (p.sample_index >= 0) {
        return source.read(coord, uint(p.sample_index));
    }
    float4 sum = source.read(coord, 0);
    for (uint i = 1; i < p.samples; ++i) {
        sum += source.read(coord, i);
    }
    return sum / float(max(p.samples, 1u));
}

struct UiVertexIn {
    float2 pos   [[attribute(0)]];
    float2 uv    [[attribute(1)]];
    float4 color [[attribute(2)]];
};

struct UiVarying {
    float4 position [[position]];
    float2 uv;
    float4 color;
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

fragment float4 naruto_ui_ps(
    UiVarying in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler smp [[sampler(0)]])
{
    return tex.sample(smp, in.uv) * in.color;
}
