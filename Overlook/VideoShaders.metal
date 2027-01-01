#include <metal_stdlib>
using namespace metal;

struct VideoQuadUniforms {
    float2 scale;
    float2 uvMin;
    float2 uvMax;
    uint rotationDegrees;
    uint padding;
};

struct ColorConversionUniforms {
    float3x3 matrix;
    float3 offsets;
};

struct VideoVertexOut {
    float4 position [[position]];
    float2 texCoord;
};

constant float2 kQuadPositions[4] = {
    float2(-1.0,  1.0),
    float2(-1.0, -1.0),
    float2( 1.0,  1.0),
    float2( 1.0, -1.0)
};

constant float2 kQuadTexCoords[4] = {
    float2(0.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 0.0),
    float2(1.0, 1.0)
};

constexpr sampler kLinearClampSampler(
    coord::normalized,
    address::clamp_to_edge,
    filter::linear
);

static inline float2 rotateUV(float2 uv, uint rotationDegrees) {
    switch (rotationDegrees) {
        case 90:
            return float2(uv.y, 1.0 - uv.x);
        case 180:
            return float2(1.0 - uv.x, 1.0 - uv.y);
        case 270:
            return float2(1.0 - uv.y, uv.x);
        default:
            return uv;
    }
}

static inline float2 clampedUV(float2 uv, float2 uvMin, float2 uvMax, texture2d<float> tex) {
    float2 texSize = float2(tex.get_width(), tex.get_height());
    float2 halfTexel = 0.5 / max(texSize, float2(1.0));
    float2 mid = 0.5 * (uvMin + uvMax);
    float2 lo = min(uvMin + halfTexel, mid);
    float2 hi = max(uvMax - halfTexel, mid);
    return clamp(uv, lo, hi);
}

static inline float4 convertYUVToRGBA(float3 yuv, constant ColorConversionUniforms &color) {
    return float4(saturate(color.matrix * (yuv - color.offsets)), 1.0);
}

vertex VideoVertexOut videoVertexShader(
    uint vertexID [[vertex_id]],
    constant VideoQuadUniforms &quad [[buffer(0)]]
) {
    VideoVertexOut out;
    float2 pos = kQuadPositions[vertexID] * quad.scale;
    out.position = float4(pos, 0.0, 1.0);
    float2 rotated = rotateUV(kQuadTexCoords[vertexID], quad.rotationDegrees);
    out.texCoord = mix(quad.uvMin, quad.uvMax, rotated);
    return out;
}

fragment float4 nv12FragmentShader(
    VideoVertexOut in [[stage_in]],
    texture2d<float> yTex [[texture(0)]],
    texture2d<float> uvTex [[texture(1)]],
    constant VideoQuadUniforms &quad [[buffer(0)]],
    constant ColorConversionUniforms &color [[buffer(1)]]
) {
    float y = yTex.sample(kLinearClampSampler, clampedUV(in.texCoord, quad.uvMin, quad.uvMax, yTex)).r;
    float2 uv = uvTex.sample(kLinearClampSampler, clampedUV(in.texCoord, quad.uvMin, quad.uvMax, uvTex)).rg;
    return convertYUVToRGBA(float3(y, uv.x, uv.y), color);
}

fragment float4 i420FragmentShader(
    VideoVertexOut in [[stage_in]],
    texture2d<float> yTex [[texture(0)]],
    texture2d<float> uTex [[texture(1)]],
    texture2d<float> vTex [[texture(2)]],
    constant VideoQuadUniforms &quad [[buffer(0)]],
    constant ColorConversionUniforms &color [[buffer(1)]]
) {
    float y = yTex.sample(kLinearClampSampler, clampedUV(in.texCoord, quad.uvMin, quad.uvMax, yTex)).r;
    float u = uTex.sample(kLinearClampSampler, clampedUV(in.texCoord, quad.uvMin, quad.uvMax, uTex)).r;
    float v = vTex.sample(kLinearClampSampler, clampedUV(in.texCoord, quad.uvMin, quad.uvMax, vTex)).r;
    return convertYUVToRGBA(float3(y, u, v), color);
}

fragment float4 bgraFragmentShader(
    VideoVertexOut in [[stage_in]],
    texture2d<float> bgraTex [[texture(0)]],
    constant VideoQuadUniforms &quad [[buffer(0)]]
) {
    float3 rgb = bgraTex.sample(kLinearClampSampler, clampedUV(in.texCoord, quad.uvMin, quad.uvMax, bgraTex)).rgb;
    return float4(rgb, 1.0);
}
