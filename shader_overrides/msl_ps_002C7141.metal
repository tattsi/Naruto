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

struct msl_ps_002C7141_out
{
    half4 out_var_SV_Target0 [[color(0)]];
};

struct msl_ps_002C7141_in
{
    float4 in_var_TEXCOORD0 [[user(locn0)]];
    float4 in_var_TEXCOORD1 [[user(locn1)]];
    float4 in_var_COLOR0 [[user(locn16)]];
};

fragment msl_ps_002C7141_out msl_ps_002C7141(msl_ps_002C7141_in in [[stage_in]], const device spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], const device spvDescriptorSetBuffer3& spvDescriptorSet3 [[buffer(3)]], constant type_ConstantBuffer_PushConstants& g_PushConstants [[buffer(4)]])
{
    spvDescriptorArray<texture2d<half>> g_Texture2DDescriptorHeap {spvDescriptorSet0.g_Texture2DDescriptorHeap};
    spvDescriptorArray<sampler> g_SamplerDescriptorHeap {spvDescriptorSet3.g_SamplerDescriptorHeap};

    msl_ps_002C7141_out out = {};
    const uint tex_idx = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 4ul));
    const uint smp_idx = *(reinterpret_cast<const constant uint*>(g_PushConstants.SharedConstants + 196ul));
    const half4 tex1 = g_Texture2DDescriptorHeap[tex_idx].sample(g_SamplerDescriptorHeap[smp_idx], in.in_var_TEXCOORD1.xy);
    const half4 p0   = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants)));
    const half4 p144 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 144ul)));
    const half4 p160 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 160ul)));
    const float t0z  = in.in_var_TEXCOORD0.z;
    const half fade  = saturate((t0z > 0.0f) ? half(t0z) : (-half(t0z) * 20.0h));
    const half4 c0   = half4(in.in_var_COLOR0);
    const half4 modv = (tex1 * p144.x) * c0;
    const half3 lit  = (modv.xyz * p160.xyz) * (1.0h - fade);
    half4 c = half4(saturate(fma(p0.xyz - lit, half(in.in_var_TEXCOORD0.w), lit)), saturate(modv.w * p160.w));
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
            float ref = *(reinterpret_cast<const constant float*>(g_PushConstants.SharedConstants + 272ul));
            c.w = half(0.5f + ((float(c.w) - ref) / precise::max(fwidth(float(c.w)), 1e-6f)));
        }
    }
    out.out_var_SV_Target0 = c;
    return out;
}
