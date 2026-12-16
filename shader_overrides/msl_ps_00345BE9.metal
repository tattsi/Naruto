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

struct msl_ps_00345BE9_out
{
    half4 out_var_SV_Target0 [[color(0)]];
};

struct msl_ps_00345BE9_in
{
    float4 in_var_TEXCOORD0 [[user(locn0)]];
    float4 in_var_TEXCOORD1 [[user(locn1)]];
    float4 in_var_TEXCOORD2 [[user(locn2)]];
    float4 in_var_TEXCOORD3 [[user(locn3)]];
    float4 in_var_TEXCOORD4 [[user(locn4)]];
    float4 in_var_TEXCOORD5 [[user(locn5)]];
    float4 in_var_TEXCOORD7 [[user(locn7)]];
    float4 in_var_COLOR0 [[user(locn16)]];
    float4 in_var_COLOR1 [[user(locn17)]];
};

fragment msl_ps_00345BE9_out msl_ps_00345BE9(msl_ps_00345BE9_in in [[stage_in]], const device spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], const device spvDescriptorSetBuffer3& spvDescriptorSet3 [[buffer(3)]], constant type_ConstantBuffer_PushConstants& g_PushConstants [[buffer(4)]])
{
    spvDescriptorArray<texture2d<half>> g_Texture2DDescriptorHeap {spvDescriptorSet0.g_Texture2DDescriptorHeap};
    spvDescriptorArray<sampler> g_SamplerDescriptorHeap {spvDescriptorSet3.g_SamplerDescriptorHeap};

    msl_ps_00345BE9_out out = {};
    const uint tex_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants));
    const uint smp_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 192ul));
    const uint nrm_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 8ul));
    const uint nsmp_idx = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 200ul));
    const uint sh_idx   = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 20ul));
    const uint shs_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 212ul));

    const half4 tex0   = g_Texture2DDescriptorHeap[tex_idx].sample(g_SamplerDescriptorHeap[smp_idx], in.in_var_TEXCOORD0.xy);
    const half2 nrm_xy = fma(g_Texture2DDescriptorHeap[nrm_idx].sample(g_SamplerDescriptorHeap[nsmp_idx], in.in_var_TEXCOORD0.xy).xy, 2.0h, -1.0h);
    const half sh_y    = g_Texture2DDescriptorHeap[sh_idx].sample(g_SamplerDescriptorHeap[shs_idx], in.in_var_TEXCOORD1.xy).y;

    const half4 p0    = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants)));
    const half4 p16   = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 16ul)));
    const half4 p32   = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 32ul)));
    const half4 p48   = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 48ul)));
    const float4 p64f = *(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 64ul));
    const half4 p64   = half4(p64f);
    const half4 p80   = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 80ul)));
    const half4 p96   = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 96ul)));
    const half4 p144  = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 144ul)));
    const half4 p160  = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 160ul)));
    const half4 p176  = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 176ul)));
    const half4 p192  = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 192ul)));
    const half4 p208  = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 208ul)));

    const half4 c0 = half4(in.in_var_COLOR0);
    const half col1x = half(in.in_var_COLOR1.x);

    const half2 n_sc = nrm_xy * p192.z;
    const half nz_sq = 1.0h - dot(nrm_xy, nrm_xy);
    const half inv_n = half(rsqrt(precise::max(abs(float(dot(n_sc, n_sc) + nz_sq)), 1e-8f)));
    const half3 N_zxy = half3(sqrt(abs(nz_sq)) * inv_n, n_sc.x * inv_n, n_sc.y * inv_n);

    const half4 tc2 = half4(in.in_var_TEXCOORD2);
    const half4 tc3 = half4(in.in_var_TEXCOORD3);
    const half3 tc4 = half4(in.in_var_TEXCOORD4).xyz;
    const half3 tc5 = half4(in.in_var_TEXCOORD5).xyz;

    const half3 L2 = tc2.xyz * half(rsqrt(precise::max(abs(float(dot(tc2.zxy, tc2.zxy))), 1e-8f)));
    const half3 L3 = tc3.xyz * half(rsqrt(precise::max(abs(float(dot(tc3.zxy, tc3.zxy))), 1e-8f)));
    const half3 L5 = tc5 * half(rsqrt(precise::max(abs(float(dot(tc5.zxy, tc5.zxy))), 1e-8f)));
    const half3 H  = fma(tc4, half(rsqrt(precise::max(abs(float(dot(tc4.zxy, tc4.zxy))), 1e-8f))), L5);
    const half3 H_n = H * half(rsqrt(precise::max(abs(float(dot(H.zxy, H.zxy))), 1e-8f)));

    const half ndotl2_raw = dot(L2.zxy, N_zxy);
    const half ndotl3     = dot(L3.zxy, N_zxy);
    const half ndotl5     = max(dot(L5.zxy, N_zxy) * col1x, 0.0h);
    const half ndoth      = max(dot(H_n.zxy, N_zxy), 0.0h);

    const float p64y_s   = (abs(p64f.y) < 1e-4f) ? ((p64f.y < 0.0f) ? -1e-4f : 1e-4f) : p64f.y;
    const half att_dist  = half(saturate(1.0f - (in.in_var_TEXCOORD3.w - p64f.w) / p64y_s));
    const half w_l3      = saturate(p64.x * (ndotl3 + 0.25h));
    const half3 c_rim    = fma(p32.xyz - p48.xyz, max(ndotl2_raw, 0.0h), p48.xyz) * (p48.w * p16.w);
    const half3 c_amb2   = p16.xyz * p64.z;
    const half3 c_blend  = fma(c_amb2 * (1.0h - w_l3), att_dist, c_rim * w_l3);
    const half hemi_k    = fma(p80.y - p80.x, fma(ndotl2_raw, 0.5h, 0.5h), p80.x);

    const half3 alb      = (fma(tex0.xyz - p160.xyz, p160.w, p160.xyz) * 2.0h) * c0.xyz;
    const half3 sh_att   = fma(sh_y - 1.0h, 1.0h - p208.xyz, 1.0h);
    const half3 diff_l   = fma(ndotl5, p96.xyz, p144.xyz) + half4(in.in_var_TEXCOORD7).xyz;
    const half3 diff_tot = fma(c_blend, hemi_k, diff_l);
    const half spec_g    = max(p192.y, 0.0h) * (min(ndotl5 * 5.0h, 1.0h) * col1x);
    const half spec_v    = spec_g * half(exp2(float(p192.x) * log2(precise::max(float(ndoth), 1e-8f))));

    const half3 lit = fma(spec_v * p96.xyz, p176.xyz, (alb * sh_att) * diff_tot);
    half4 c = half4(saturate(fma(p0.xyz - lit, tc2.w, lit)), saturate(tex0.w * c0.w));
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
