#ifndef MCPE_WATCH_METAL_TYPES_H
#define MCPE_WATCH_METAL_TYPES_H

#include <simd/simd.h>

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
    unsigned int fogMode;
    unsigned int lightingEnabled;
    unsigned int lightEnabled[2];
    unsigned int fogEnabled;
    unsigned int alphaFunc;
    unsigned int alphaTestEnabled;
    unsigned int textureEnabled;
    unsigned int samplerMode;
    float depthBias;
    float slopeBias;
} WatchMetalUniforms;

#endif
