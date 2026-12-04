#ifndef MCPE_WATCH_OPENAL_AL_H
#define MCPE_WATCH_OPENAL_AL_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef int32_t ALint;
typedef uint32_t ALuint;
typedef int32_t ALenum;
typedef float ALfloat;
typedef int32_t ALsizei;
typedef uint8_t ALboolean;
typedef char ALchar;
typedef void ALvoid;
#define AL_FALSE 0
#define AL_TRUE 1
#define AL_NO_ERROR 0
#define AL_INVALID_VALUE 0xA003
#define AL_INVALID_OPERATION 0xA004
#define AL_MONO8 0x1100
#define AL_MONO16 0x1101
#define AL_STEREO8 0x1102
#define AL_STEREO16 0x1103
#define AL_FORMAT_MONO8 AL_MONO8
#define AL_FORMAT_MONO16 AL_MONO16
#define AL_FORMAT_STEREO8 AL_STEREO8
#define AL_FORMAT_STEREO16 AL_STEREO16
#define AL_REFERENCE_DISTANCE 0x1020
#define AL_ROLLOFF_FACTOR 0x1021
#define AL_MAX_DISTANCE 0x1023
#define AL_PITCH 0x1003
#define AL_GAIN 0x100A
#define AL_LOOPING 0x1007
#define AL_BUFFER 0x1009
#define AL_POSITION 0x1004
#define AL_VELOCITY 0x1006
#define AL_ORIENTATION 0x100F
#define AL_SOURCE_STATE 0x1010
#define AL_PLAYING 0x1012
#define AL_PAUSED 0x1013
#define AL_STOPPED 0x1014
#define AL_LINEAR_DISTANCE_CLAMPED 0x102003
ALenum alGetError(void);
void alDistanceModel(ALenum);
void alGenSources(ALsizei, ALuint*);
void alDeleteSources(ALsizei, const ALuint*);
void alSourcef(ALuint, ALenum, ALfloat);
void alSourcei(ALuint, ALenum, ALint);
void alSource3f(ALuint, ALenum, ALfloat, ALfloat, ALfloat);
void alGetSourcei(ALuint, ALenum, ALint*);
void alSourcePlay(ALuint);
void alListenerfv(ALenum, const ALfloat*);
void alGenBuffers(ALsizei, ALuint*);
void alDeleteBuffers(ALsizei, const ALuint*);
void alBufferData(ALuint, ALenum, const ALvoid*, ALsizei, ALsizei);
#ifdef __cplusplus
}
#endif
#endif
