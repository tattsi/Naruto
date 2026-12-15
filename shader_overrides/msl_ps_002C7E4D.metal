/* FAST_MATH */
#pragma clang diagnostic ignored "-Wmissing-prototypes"
#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;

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

struct msl_ps_002C7E4D_out
{
    half4 out_var_SV_Target0 [[color(0)]];
};

struct msl_ps_002C7E4D_in
{
    float4 in_var_COLOR0 [[user(locn16)]];
};

fragment msl_ps_002C7E4D_out msl_ps_002C7E4D(msl_ps_002C7E4D_in in [[stage_in]], constant type_ConstantBuffer_PushConstants& g_PushConstants [[buffer(4)]])
{
    msl_ps_002C7E4D_out out = {};
    const half4 p0   = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants)));
    const half4 p144 = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 144ul)));
    const half4 c0   = half4(in.in_var_COLOR0);
    const half3 base = fma(c0.xyz - 1.0h, p144.w, 1.0h);
    half4 c = half4(saturate(fma(p0.xyz - base, c0.w, base)), 1.0h);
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
