#ifndef MCPE_WATCH_GL_RENDERER_H
#define MCPE_WATCH_GL_RENDERER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int WatchGLCreateContext(int width, int height);
void WatchGLResize(int width, int height);
void WatchGLBeginFrame(void);
// Publishes the frame. Must be called after the last draw and before the scene is read; anything
// the frame did not draw is hidden there, so the host never presents a partial frame.
void WatchGLFinishFrame(void);
// Returns the SceneKit scene built for the current frame, bridged as an unretained Objective-C
// object. It is handed to a WKInterfaceSCNScene, which is the SceneKit host Apple supports on
// watchOS; SK3DNode inside a SwiftUI SpriteView never presented geometry on watchOS.
void* WatchGLGetScene(void);
// Returns the camera node the host must use as its pointOfView, bridged as an unretained
// Objective-C object. Without a pointOfView SceneKit draws the background but no geometry.
void* WatchGLGetCamera(void);
// Returns 1 on success. pixels must contain at least width * height * 4 bytes.
int WatchGLEndFrame(uint8_t* pixels, int byteCount);
void WatchGLDestroyContext(void);
int WatchGLWidth(void);
int WatchGLHeight(void);
uint64_t WatchGLInvalidVertexReads(void);
void WatchGLSetStageDiagnostics(int enabled);
void WatchGLStage(const char* stage);
// 1 discards cut-out texels with a fragment shader modifier, 0 blends them away instead.
void WatchGLSetAlphaTestMode(int mode);
// 0 transforms, clips and lights every vertex on the CPU, 1 hands the whole vertex stage to the
// GPU: SceneKit receives the GL matrices and does the transform, near-plane clipping, lighting
// and rasterisation itself.
void WatchGLSetVertexMode(int mode);
// Bit per GL layer: bit 0 is the world, bit 1 the layer drawn after the first depth clear, and
// so on. Used to isolate a single band.
void WatchGLSetBandMask(int mask);

#ifdef __cplusplus
}
#endif
#endif
