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

struct msl_ps_002C5939_out
{
    half4 out_var_SV_Target0 [[color(0)]];
};

fragment msl_ps_002C5939_out msl_ps_002C5939(constant type_ConstantBuffer_PushConstants& g_PushConstants [[buffer(4)]])
{
    msl_ps_002C5939_out out = {};
    half4 p = half4(*(reinterpret_cast<const constant float4*>(g_PushConstants.PixelShaderConstants + 144ul)));
    half4 c = half4(saturate(p.xyz * 2.0h), saturate(p.w));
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
