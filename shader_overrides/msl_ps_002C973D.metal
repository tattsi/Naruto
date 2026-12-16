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

struct msl_ps_002C973D_out
{
    half4 out_var_SV_Target0 [[color(0)]];
};

struct msl_ps_002C973D_in
{
    float4 in_var_TEXCOORD0 [[user(locn0)]];
    float4 in_var_TEXCOORD1 [[user(locn1)]];
    float4 in_var_COLOR0 [[user(locn16)]];
};

fragment msl_ps_002C973D_out msl_ps_002C973D(msl_ps_002C973D_in in [[stage_in]], const device spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], const device spvDescriptorSetBuffer3& spvDescriptorSet3 [[buffer(3)]], constant type_ConstantBuffer_PushConstants& g_PushConstants [[buffer(4)]])
{
    spvDescriptorArray<texture2d<half>> g_Texture2DDescriptorHeap {spvDescriptorSet0.g_Texture2DDescriptorHeap};
    spvDescriptorArray<sampler> g_SamplerDescriptorHeap {spvDescriptorSet3.g_SamplerDescriptorHeap};

    msl_ps_002C973D_out out = {};
    uint tex_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants));
    uint smp_idx  = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 192ul));
    uint tex1_idx = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 4ul));
    uint smp1_idx = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 196ul));
    half4 tex0 = g_Texture2DDescriptorHeap[tex_idx].sample(g_SamplerDescriptorHeap[smp_idx], in.in_var_TEXCOORD0.xy);
    half4 tex1 = g_Texture2DDescriptorHeap[tex1_idx].sample(g_SamplerDescriptorHeap[smp1_idx], in.in_var_TEXCOORD1.xy);
    half4 p144 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 144ul)));
    half4 p160 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 160ul)));
    half4 blended = mix(tex0, tex1, p144.x) * half4(in.in_var_COLOR0);
    float z = in.in_var_TEXCOORD0.z;
    half fade = 1.0h - saturate(half((z > 0.0f) ? z : (-z * 20.0f)));
    half4 c = half4(saturate((blended.xyz * p160.xyz) * fade), saturate(p160.w * blended.w));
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
