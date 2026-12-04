#import <AVFoundation/AVFoundation.h>
#import <OpenAL/al.h>
#import <OpenAL/alc.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <mutex>
#include <vector>

namespace {
struct Source {
    AVAudioPlayerNode* node = nil;
    ALuint buffer = 0;
    float volume = 1;
    float pitch = 1;
    float position[3] = {0,0,0};
    bool looping = false;
};
struct Buffer {
    std::vector<uint8_t> pcm;
    ALenum format = 0;
    ALsizei sampleRate = 0;
};
struct AudioState {
    AVAudioEngine* engine = nil;
    std::map<ALuint,Source> sources;
    std::map<ALuint,Buffer> buffers;
    ALuint nextSource = 1;
    ALuint nextBuffer = 1;
    ALenum error = AL_NO_ERROR;
    float listenerAngle = 0;
    std::mutex mutex;
};
AudioState& audio() { static AudioState state; return state; }
void setError(ALenum value) { auto& a=audio(); if(a.error==AL_NO_ERROR)a.error=value; }
Source* source(ALuint id) { auto& a=audio();auto it=a.sources.find(id);return it==a.sources.end()?nullptr:&it->second; }
AVAudioPCMBuffer* pcmBuffer(const Buffer& b,float pitch) {
    int channels=(b.format==AL_STEREO8||b.format==AL_STEREO16)?2:1;
    int width=(b.format==AL_MONO16||b.format==AL_STEREO16)?2:1;
    if(channels<1||b.sampleRate<=0||b.pcm.empty())return nil;
    pitch=std::max(0.5f,std::min(2.0f,pitch));
    size_t inputFrames=b.pcm.size()/(channels*width);
    auto sample=[&](size_t frame,int channel)->float {
        size_t offset=(frame*channels+channel)*width;
        if(width==2){int16_t value;std::memcpy(&value,b.pcm.data()+offset,2);return value/32768.0f;}
        return ((int)b.pcm[offset]-128)/128.0f;
    };
    AVAudioFormat* format=[[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:44100 channels:2 interleaved:NO];
    AVAudioFrameCount frames=(AVAudioFrameCount)std::ceil(inputFrames*44100.0/(b.sampleRate*pitch));
    AVAudioPCMBuffer* out=[[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
    out.frameLength=frames;
    float* left=out.floatChannelData[0];float* right=out.floatChannelData[1];
    for(AVAudioFrameCount i=0;i<frames;i++){
        double position=(double)i*b.sampleRate*pitch/44100.0;
        size_t first=std::min((size_t)position,inputFrames-1),second=std::min(first+1,inputFrames-1);
        float fraction=(float)(position-first);
        float l0=sample(first,0),l1=sample(second,0);
        float r0=sample(first,channels-1),r1=sample(second,channels-1);
        left[i]=l0+(l1-l0)*fraction;right[i]=r0+(r1-r0)*fraction;
    }
    return out;
}
void startEngine() {
    auto& a=audio();if(!a.engine)return;
    if(!a.engine.running){NSError* error=nil;[a.engine startAndReturnError:&error];if(error)NSLog(@"MCPE watch audio: %@",error);}
}
}

extern "C" {
ALCdevice* alcOpenDevice(const ALCchar*) { return new ALCdevice{}; }
ALCcontext* alcCreateContext(ALCdevice*, const ALCint*) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();
    if(!a.engine){a.engine=[AVAudioEngine new];}
    return new ALCcontext{};
}
ALCboolean alcMakeContextCurrent(ALCcontext* context) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();
    if(!context){if(a.engine.running)[a.engine pause];return ALC_TRUE;}
    // AVAudioEngine cannot be prepared before any player node is attached.
    // startEngine() starts it lazily from alSourcePlay after the node graph exists.
    return ALC_TRUE;
}
void alcDestroyContext(ALCcontext* context) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();
    if(a.engine)[a.engine stop];for(auto& item:a.sources)if(item.second.node)[a.engine detachNode:item.second.node];a.sources.clear();delete context;
}
ALCboolean alcCloseDevice(ALCdevice* device) { delete device;return ALC_TRUE; }
ALenum alGetError(void) { auto& a=audio();auto e=a.error;a.error=AL_NO_ERROR;return e; }
void alDistanceModel(ALenum) {}
void alGenSources(ALsizei count,ALuint* ids) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();if(!a.engine)a.engine=[AVAudioEngine new];
    AVAudioFormat* format=[[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:44100 channels:2 interleaved:NO];
    for(int i=0;i<count;i++){ALuint id=a.nextSource++;ids[i]=id;Source s;s.node=[AVAudioPlayerNode new];a.sources[id]=s;[a.engine attachNode:s.node];[a.engine connect:s.node to:a.engine.mainMixerNode format:format];}
}
void alDeleteSources(ALsizei count,const ALuint* ids) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();
    for(int i=0;i<count;i++){auto it=a.sources.find(ids[i]);if(it!=a.sources.end()){[it->second.node stop];if(a.engine)[a.engine detachNode:it->second.node];a.sources.erase(it);}}
}
void alSourcef(ALuint id,ALenum property,ALfloat value) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto* s=source(id);if(!s){setError(AL_INVALID_VALUE);return;}
    if(property==AL_GAIN)s->volume=std::max(0.0f,value);else if(property==AL_PITCH)s->pitch=std::max(0.5f,std::min(2.0f,value));
}
void alSourcei(ALuint id,ALenum property,ALint value) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto* s=source(id);if(!s){setError(AL_INVALID_VALUE);return;}
    if(property==AL_BUFFER)s->buffer=(ALuint)value;else if(property==AL_LOOPING)s->looping=value!=AL_FALSE;
}
void alSource3f(ALuint id,ALenum property,ALfloat x,ALfloat y,ALfloat z) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto* s=source(id);if(!s)return;if(property==AL_POSITION){s->position[0]=x;s->position[1]=y;s->position[2]=z;}
}
void alGetSourcei(ALuint id,ALenum property,ALint* value) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto* s=source(id);if(!s||!value)return;
    if(property==AL_SOURCE_STATE)*value=s->node.playing?AL_PLAYING:AL_STOPPED;else if(property==AL_BUFFER)*value=s->buffer;
}
void alSourcePlay(ALuint id) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();auto* s=source(id);if(!s||!a.engine)return;
    auto bit=a.buffers.find(s->buffer);if(bit==a.buffers.end()){setError(AL_INVALID_OPERATION);return;}
    AVAudioPCMBuffer* buffer=pcmBuffer(bit->second,s->pitch);if(!buffer)return;
    [s->node stop];s->node.volume=s->volume;
    float dx=s->position[0],dz=s->position[2];float rotated=dx*std::cos(a.listenerAngle)-dz*std::sin(a.listenerAngle);
    s->node.pan=std::max(-1.0f,std::min(1.0f,rotated/12.0f));
    float distance=std::sqrt(dx*dx+s->position[1]*s->position[1]+dz*dz);s->node.volume=s->volume*std::max(0.0f,1.0f-distance/20.0f);
    startEngine();[s->node scheduleBuffer:buffer atTime:nil options:s->looping?AVAudioPlayerNodeBufferLoops:0 completionHandler:nil];[s->node play];
}
void alListenerfv(ALenum property,const ALfloat* values) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();
    if(property==AL_ORIENTATION&&values)a.listenerAngle=std::atan2(-values[0],values[2]);
}
void alGenBuffers(ALsizei count,ALuint* ids) { std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();for(int i=0;i<count;i++){ids[i]=a.nextBuffer++;a.buffers[ids[i]]={};} }
void alDeleteBuffers(ALsizei count,const ALuint* ids) { std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();for(int i=0;i<count;i++)a.buffers.erase(ids[i]); }
void alBufferData(ALuint id,ALenum format,const ALvoid* data,ALsizei size,ALsizei rate) {
    std::lock_guard<std::mutex> lock(audio().mutex);auto& a=audio();auto it=a.buffers.find(id);if(it==a.buffers.end()||size<0||rate<=0){setError(AL_INVALID_VALUE);return;}
    auto& b=it->second;b.format=format;b.sampleRate=rate;b.pcm.resize(size);if(data&&size)std::memcpy(b.pcm.data(),data,size);
}
}
