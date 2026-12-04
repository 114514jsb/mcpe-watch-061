#ifndef MCPE_WATCH_OPENAL_ALC_H
#define MCPE_WATCH_OPENAL_ALC_H
#include <OpenAL/al.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct ALCdevice { int unused; } ALCdevice;
typedef struct ALCcontext { int unused; } ALCcontext;
typedef char ALCchar;
typedef int32_t ALCint;
typedef uint8_t ALCboolean;
#define ALC_FALSE 0
#define ALC_TRUE 1
ALCdevice* alcOpenDevice(const ALCchar*);
ALCcontext* alcCreateContext(ALCdevice*, const ALCint*);
ALCboolean alcMakeContextCurrent(ALCcontext*);
void alcDestroyContext(ALCcontext*);
ALCboolean alcCloseDevice(ALCdevice*);
#ifdef __cplusplus
}
#endif
#endif
