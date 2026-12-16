/* FAST_MATH */
#pragma clang diagnostic ignored "-Wmissing-prototypes"
#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;

template<typename T>
struct spvDescriptor { T value; };

template<typename T>
struct spvDescriptorArray
{
    spvDescriptorArray(const device spvDescriptor<T>* ptr_) : ptr(&ptr_->value) {}
    spvDescriptorArray(const device void *ptr_) : spvDescriptorArray(static_cast<const device spvDescriptor<T>*>(ptr_)) {}
    const device T& operator [] (size_t i) const { return ptr[i]; }
    const device T* ptr;
};

constant uint g_SpecConstants_tmp [[function_constant(0)]];
constant uint g_SpecConstants = is_function_constant_defined(g_SpecConstants_tmp) ? g_SpecConstants_tmp : 0u;
constant uint _1 = (g_SpecConstants & 2u);
constant uint _2 = (g_SpecConstants & 8u);

struct type_ConstantBuffer_PushConstants
{
    ulong VertexShaderConstants;
    ulong PixelShaderConstants;
    ulong SharedConstants;
};

struct spvDescriptorSetBuffer0
{
    spvDescriptor<texture2d<half>> g_Texture2DDescriptorHeap [[id(0)]][1];
};

struct spvDescriptorSetBuffer3
{
    spvDescriptor<sampler> g_SamplerDescriptorHeap [[id(0)]][1];
};

struct msl_ps_002DF12D_out
{
    half4 out_var_SV_Target0 [[color(0)]];
};

struct msl_ps_002DF12D_in
{
    float4 in_var_TEXCOORD0 [[user(locn0)]];
    float4 in_var_TEXCOORD4 [[user(locn4)]];
    float4 in_var_COLOR1 [[user(locn17)]];
};

fragment msl_ps_002DF12D_out msl_ps_002DF12D(msl_ps_002DF12D_in in [[stage_in]], const device spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], const device spvDescriptorSetBuffer3& spvDescriptorSet3 [[buffer(3)]], constant type_ConstantBuffer_PushConstants& g_PushConstants [[buffer(4)]])
{
    spvDescriptorArray<texture2d<half>> g_Texture2DDescriptorHeap {spvDescriptorSet0.g_Texture2DDescriptorHeap};
    spvDescriptorArray<sampler> g_SamplerDescriptorHeap {spvDescriptorSet3.g_SamplerDescriptorHeap};

    msl_ps_002DF12D_out out = {};
    uint tex_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants));
    uint smp_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 192ul));
    uint nrm_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 8ul));
    uint nsmp_idx = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 200ul));
    half4 tex0 = g_Texture2DDescriptorHeap[tex_idx].sample(g_SamplerDescriptorHeap[smp_idx], in.in_var_TEXCOORD0.xy);
    half2 nrm_xy = fma(g_Texture2DDescriptorHeap[nrm_idx].sample(g_SamplerDescriptorHeap[nsmp_idx], in.in_var_TEXCOORD0.xy).xy, 2.0h, -1.0h);

    half4 p96  = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 96ul)));
    half4 p144 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 144ul)));
    half4 p160 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 160ul)));
    half4 p176 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 176ul)));
    half4 p192 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 192ul)));
    half4 p208 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 208ul)));
    half4 p224 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 224ul)));

    half3 albedo = fma(tex0.xyz - p160.xyz, p160.w, p160.xyz);
    half2 n_sc = nrm_xy.yx * p176.z;
    half nz_sq = 1.0h - dot(nrm_xy, nrm_xy);
    half inv_n = half(rsqrt(precise::max(abs(float(dot(n_sc, n_sc) + nz_sq)), 1e-8f)));
    half3 N = half3(half(sqrt(abs(float(nz_sq)))) * inv_n, n_sc.x * inv_n, n_sc.y * inv_n);

    half3 t4_zyx = half4(in.in_var_TEXCOORD4).zyx;
    half inv_l = half(rsqrt(precise::max(abs(float(dot(t4_zyx, t4_zyx))), 1e-8f)));
    half3 L = t4_zyx * inv_l;

    half ndotl = dot(L, N);
    half col1x = half(in.in_var_COLOR1.x);
    half3 diff_base = max(ndotl * col1x, 0.0h) * p96.xyz;

    half hw = abs(tex0.x) + abs(tex0.y);
    half edge0 = p192.x - hw;
    float hw_s = (abs(float(2.0h * hw)) < 1e-4f) ? ((float(hw) < 0.0f) ? -1e-4f : 1e-4f) : float(2.0h * hw);
    half inv_span = clamp(half(1.0f / hw_s), -65504.0h, 65504.0h);
    half t = saturate((ndotl - edge0) * inv_span);
    half band = (t * t) * fma(-2.0h, t, 3.0h) * col1x * tex0.w;

    half3 light2 = p224.xyz * 2.0h;
    half3 lit = fma((band * p96.xyz) * light2 - diff_base, p208.x, diff_base);
    half3 rgb = saturate(((lit + p144.xyz) * albedo) * 2.0h);
    half4 c = half4(rgb, saturate(tex0.w));
    if (_1 != 0u)
    {
        float ref = *(reinterpret_cast<const constant float*>(g_PushConstants.SharedConstants + 272ul));
        if ((float(c.w) - ref) < 0.0f)
        {
            discard_fragment();
        }
    }
    else
    {
        if (_2 != 0u)
        {
            float2 uv_px = float2(g_Texture2DDescriptorHeap[tex_idx].get_width(), g_Texture2DDescriptorHeap[tex_idx].get_height()) * in.in_var_TEXCOORD0.xy;
            float2 ddx = dfdx(uv_px);
            float2 ddy = dfdy(uv_px);
            float a = float(c.w) * (1.0f + (precise::max(0.0f, 0.5f * log2(precise::max(precise::max(dot(ddx, ddx), dot(ddy, ddy)), 1e-10f))) * 0.25f));
            float ref = *(reinterpret_cast<const constant float*>(g_PushConstants.SharedConstants + 272ul));
            c.w = half(0.5f + ((a - ref) / precise::max(fwidth(a), 1e-6f)));
        }
    }
    out.out_var_SV_Target0 = c;
    return out;
}
