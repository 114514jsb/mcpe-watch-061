#ifndef MCPE_WATCH_METAL_TYPES_H
#define MCPE_WATCH_METAL_TYPES_H

#include <simd/simd.h>
#include <stdint.h>

typedef struct {
    matrix_float4x4 projectionMatrix;
    matrix_float4x4 modelViewMatrix;
    matrix_float4x4 textureMatrix;
    vector_float4 globalAmbient;
    vector_float4 fogColor;
    vector_float4 lightPosition[2];
    vector_float4 lightAmbient[2];
    vector_float4 lightDiffuse[2];
    float fogStart;
    float fogEnd;
    float fogDensity;
    float alphaRef;
    uint32_t fogMode;
    uint32_t lightingEnabled;
    uint32_t lightEnabled[2];
    uint32_t fogEnabled;
    uint32_t alphaFunc;
    uint32_t alphaTestEnabled;
    uint32_t textureEnabled;
} WatchMetalUniforms;

#endif
