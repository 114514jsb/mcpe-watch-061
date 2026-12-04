#include <metal_stdlib>
#include "WatchMetalTypes.h"

using namespace metal;

struct WatchVertexIn {
    float3 position [[attribute(0)]];
    float3 normal [[attribute(1)]];
    float4 color [[attribute(2)]];
    float2 texCoord [[attribute(3)]];
};

struct WatchVertexOut {
    float4 position [[position]];
    float4 color;
    float2 texCoord;
    float viewDepth;
    float pointSize [[point_size]];
};

static float3 safeNormalize(float3 value) {
    float magnitude = length(value);
    return magnitude > 0.000001f ? value / magnitude : float3(0.0f);
}

vertex WatchVertexOut watchVertex(
    WatchVertexIn in [[stage_in]],
    constant WatchMetalUniforms& uniforms [[buffer(1)]]) {
    WatchVertexOut out;
    float4 viewPosition = uniforms.modelViewMatrix * float4(in.position, 1.0f);
    float4 clipPosition = uniforms.projectionMatrix * viewPosition;
    out.position = clipPosition;
    // OpenGL ES clip depth is -w...w; Metal clip depth is 0...w.
    out.position.z = (clipPosition.z + clipPosition.w) * 0.5f;
    out.color = in.color;
    if (uniforms.lightingEnabled) {
        float3 normal = safeNormalize((uniforms.modelViewMatrix * float4(in.normal, 0.0f)).xyz);
        float4 light = uniforms.globalAmbient;
        for (uint index = 0; index < 2; ++index) {
            if (uniforms.lightEnabled[index]) {
                float4 position = uniforms.lightPosition[index];
                float3 direction = position.w != 0.0f
                    ? position.xyz - viewPosition.xyz
                    : position.xyz;
                direction = safeNormalize(direction);
                float diffuse = max(0.0f, dot(normal, direction));
                light += uniforms.lightAmbient[index] + uniforms.lightDiffuse[index] * diffuse;
            }
        }
        out.color = clamp(out.color * light, 0.0f, 1.0f);
    }
    out.texCoord = (uniforms.textureMatrix * float4(in.texCoord, 0.0f, 1.0f)).xy;
    out.viewDepth = -viewPosition.z;
    out.pointSize = 1.0f;
    return out;
}

static bool alphaPasses(uint function, float value, float reference) {
    switch (function) {
        case 0x0200: return false; // GL_NEVER
        case 0x0201: return value < reference;
        case 0x0202: return fabs(value - reference) < 0.00001f;
        case 0x0203: return value <= reference;
        case 0x0204: return value > reference;
        case 0x0205: return fabs(value - reference) >= 0.00001f;
        case 0x0206: return value >= reference;
        default: return true;
    }
}

fragment float4 watchFragment(
    WatchVertexOut in [[stage_in]],
    constant WatchMetalUniforms& uniforms [[buffer(0)]],
    texture2d<float> colorTexture [[texture(0)]],
    sampler textureSampler [[sampler(0)]]) {
    float4 color = in.color;
    if (uniforms.textureEnabled) {
        color *= colorTexture.sample(textureSampler, in.texCoord);
    }
    if (uniforms.alphaTestEnabled && !alphaPasses(uniforms.alphaFunc, color.a, uniforms.alphaRef)) {
        discard_fragment();
    }
    if (uniforms.fogEnabled) {
        float amount;
        if (uniforms.fogMode == 0x2601) { // GL_LINEAR
            amount = clamp((uniforms.fogEnd - in.viewDepth) /
                max(0.00001f, uniforms.fogEnd - uniforms.fogStart), 0.0f, 1.0f);
        } else {
            float distance = max(0.0f, in.viewDepth) * uniforms.fogDensity;
            amount = uniforms.fogMode == 0x0800
                ? exp(-distance)
                : exp(-distance * distance);
        }
        color = mix(uniforms.fogColor, color, amount);
    }
    return color;
}
