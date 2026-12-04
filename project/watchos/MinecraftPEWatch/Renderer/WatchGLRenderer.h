#ifndef MCPE_WATCH_GL_RENDERER_H
#define MCPE_WATCH_GL_RENDERER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int WatchGLCreateContext(int width, int height);
void WatchGLResize(int width, int height);
void WatchGLBeginFrame(void);
// Returns the SpriteKit scene built for the current frame, bridged as an unretained Objective-C object.
void* WatchGLGetScene(void);
// Returns 1 on success. pixels must contain at least width * height * 4 bytes.
int WatchGLEndFrame(uint8_t* pixels, int byteCount);
void WatchGLDestroyContext(void);
int WatchGLWidth(void);
int WatchGLHeight(void);
uint64_t WatchGLInvalidVertexReads(void);
void WatchGLSetStageDiagnostics(int enabled);
void WatchGLStage(const char* stage);

#ifdef __cplusplus
}
#endif
#endif
