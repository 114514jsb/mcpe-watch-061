#import <SpriteKit/SpriteKit.h>
#import <SceneKit/SceneKit.h>
#import <Foundation/Foundation.h>
#include "WatchGLRenderer.h"
#include <GLES/gl.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <map>
#include <unordered_map>
#include <vector>

// This renderer drives SceneKit directly through a single persistent SCNScene. The scene is hosted
// by a WKInterfaceSCNScene, which is the SceneKit host Apple supports on watchOS. The previous
// SpriteKit/SK3DNode route never presented geometry on watchOS, in the simulator or on device.

namespace {
struct Vec4 { float x=0,y=0,z=0,w=1; };
struct Mat4 { float m[16]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1}; };
static Vec4 operator*(const Mat4& m,const Vec4& v) {
    return {m.m[0]*v.x+m.m[4]*v.y+m.m[8]*v.z+m.m[12]*v.w,
        m.m[1]*v.x+m.m[5]*v.y+m.m[9]*v.z+m.m[13]*v.w,
        m.m[2]*v.x+m.m[6]*v.y+m.m[10]*v.z+m.m[14]*v.w,
        m.m[3]*v.x+m.m[7]*v.y+m.m[11]*v.z+m.m[15]*v.w};
}
static Mat4 operator*(const Mat4& a,const Mat4& b) {
    Mat4 result;
    for(int column=0;column<4;column++)for(int row=0;row<4;row++) {
        float value=0;for(int k=0;k<4;k++)value+=a.m[k*4+row]*b.m[column*4+k];
        result.m[column*4+row]=value;
    }
    return result;
}
static Mat4 fromGL(const GLfloat* values){Mat4 result;std::memcpy(result.m,values,64);return result;}
static Mat4 translation(float x,float y,float z){Mat4 result;result.m[12]=x;result.m[13]=y;result.m[14]=z;return result;}
static Mat4 scale(float x,float y,float z){Mat4 result;result.m[0]=x;result.m[5]=y;result.m[10]=z;return result;}
static Mat4 rotation(float angle,float x,float y,float z){
    float length=std::sqrt(x*x+y*y+z*z);if(!length)return{};
    x/=length;y/=length;z/=length;
    float radians=angle*3.14159265358979323846f/180,c=std::cos(radians),s=std::sin(radians),inverse=1-c;
    Mat4 result;
    result.m[0]=x*x*inverse+c;result.m[1]=x*y*inverse+z*s;result.m[2]=x*z*inverse-y*s;
    result.m[4]=y*x*inverse-z*s;result.m[5]=y*y*inverse+c;result.m[6]=y*z*inverse+x*s;
    result.m[8]=z*x*inverse+y*s;result.m[9]=z*y*inverse-x*s;result.m[10]=z*z*inverse+c;
    return result;
}
static float clampf(float value,float low,float high){return std::max(low,std::min(high,value));}
static Vec4 normalized3(Vec4 value){float length=std::sqrt(value.x*value.x+value.y*value.y+value.z*value.z);if(length){value.x/=length;value.y/=length;value.z/=length;}value.w=0;return value;}
static Vec4 operator+(const Vec4& a,const Vec4& b){return{a.x+b.x,a.y+b.y,a.z+b.z,a.w+b.w};}
static Vec4 operator*(const Vec4& a,const Vec4& b){return{a.x*b.x,a.y*b.y,a.z*b.z,a.w*b.w};}
static Vec4 operator*(const Vec4& a,float b){return{a.x*b,a.y*b,a.z*b,a.w*b};}
// Colour space note: GL fixed function worked in the same encoded space the game picked its colours
// in, and SceneKit here hands texture and vertex colours through without a colour-managed
// conversion (measured against the software rasteriser the sky, the terrain and the atlas all land
// on the same numbers). No sRGB decode is applied for that reason: the remaining colour differences
// in the frame come from blending and fog, not from colour management.

struct PointerState{GLint size=3;GLenum type=GL_FLOAT;GLsizei stride=0;const void* pointer=nullptr;GLuint buffer=0;bool enabled=false;};
// An attribute resolved once per draw, so the per-vertex path does no map lookups.
struct ResolvedAttribute{
    const uint8_t* pointer=nullptr;
    const uint8_t* bufferData=nullptr;
    size_t bufferSize=0;
    GLsizei stride=0;
    GLenum type=GL_FLOAT;
    int components=0;
    bool enabled=false;
    bool bufferBacked=false;
};
struct TextureState{
    int width=0,height=0;
    std::vector<uint8_t> pixels;
    SKTexture* texture=nil;
    // Bumped whenever the pixels are uploaded, so a cached geometry never keeps an old texture.
    uint64_t version=0;
    GLint minFilter=GL_NEAREST,magFilter=GL_NEAREST,wrapS=GL_REPEAT,wrapT=GL_REPEAT;
    // glAlphaFunc(GL_GREATER, ref) is reproduced by baking the test into a copy of the texture
    // instead of running a fragment shader: every texel at or below the reference becomes fully
    // transparent, every texel above it fully opaque. A binary alpha keeps the silhouette sharp and
    // makes the black RGB that sprite atlases store in their transparent texels invisible.
    SKTexture* cutout=nil;
    uint64_t cutoutVersion=0;
    float cutoutReference=-1;
    // Sum of the alpha channel. Animated atlases are re-uploaded every frame (water, lava) without
    // touching their alpha, so the cut-out copy only has to be rebuilt when this changes. Rebuilding
    // a 256x256 mask on every frame cost more than the whole rest of the draw.
    uint32_t alphaSignature=0;
    uint32_t cutoutSignature=0;
    // Set by an upload, cleared when the SKTexture has been rebuilt. An animated atlas is uploaded
    // a dozen times per frame, often for tiles nothing draws that frame, so the 256x256 CGImage is
    // built on first use instead of on every upload.
    bool dirty=false;
    // glBlendFunc(GL_DST_COLOR, GL_SRC_COLOR) means "2 * source * destination": the block being hit
    // and the PE block highlight both rely on it. SceneKit only offers a plain multiply, so the
    // factor of two (and the glColor that goes with it) is baked into a copy of the texture. One
    // cached copy per texture is enough - both call sites use a constant colour.
    SKTexture* overlay=nil;
    uint64_t overlayKey=0;
    uint32_t overlaySignature=0;
};
struct BufferState{
    std::vector<uint8_t> bytes;
    // Bumped on every upload. A cached draw keyed on this generation is rebuilt when the VBO changes.
    uint64_t generation=0;
    uint64_t lastUploadFrame=0;
    // A stream buffer can be re-uploaded with identical data every frame. Hashing the new bytes and
    // only bumping the generation when they really changed turns those frames into cache hits.
    // The hash is computed once per upload, not per draw, which is what used to cost ~35 ms a frame.
    uint64_t contentHash=0;
    bool dirty=false;
};
// Identity of one GL draw: everything that decides the vertex data SceneKit must hold. Two draws
// with an equal key can share one SCNGeometry, which is the whole point of the cache below.
struct DrawKey{
    GLenum mode=0;GLint first=0;GLsizei count=0;
    struct AttributeIdentity{GLuint buffer=0;const void* pointer=nullptr;GLsizei stride=0;GLenum type=0;GLint size=0;uint64_t generation=0;} attributes[4];
    float color[4]{};
    float textureMatrix[16]{};
    // Only filled for orthographic (2D) draws, where the model-view is baked into the packed
    // vertices. 2D screens translate/scale the matrix for every moving element (touch feedback
    // circle, scaled text), so the transform is part of the geometry's identity. World draws keep
    // the model-view in the node transform instead and leave this zero, so chunks stay reusable.
    float modelView[16]{};
    GLuint texture=0;uint64_t textureVersion=0;
    // 1 when the draw's UVs repeat past [0,1] and the mesh was split into tiles for it.
    uint32_t tiledUvs=0;
    uint32_t flags=0,layerBand=0,alphaReference=0,textureFlags=0;
    uint32_t blendSource=0,blendDestination=0,depthFunction=0,cullMode=0,alphaFunction=0,colorMaskBits=0;
    bool operator==(const DrawKey& other)const{return std::memcmp(this,&other,sizeof(*this))==0;}
};
struct DrawKeyHash{size_t operator()(const DrawKey& key)const{const uint8_t* bytes=(const uint8_t*)&key;uint64_t hash=1469598103934665603ull;for(size_t index=0;index<sizeof(key);index++){hash^=bytes[index];hash*=1099511628211ull;}return(size_t)hash;}};
struct LightState{Vec4 position{0,0,1,0},ambient{0,0,0,1},diffuse{1,1,1,1},specular{1,1,1,1};};
struct DisplayList{std::vector<std::function<void()>> commands;};
struct CPUVertex{float position[3]={};float normal[3]={};float color[4]={1,1,1,1};float uv[2]={};};
// A vertex after the model-view transform, carrying everything the CPU has to interpolate when
// it clips the primitive against the near plane.
struct ClipVertex{Vec4 view;Vec4 clip;float normal[3]={};float color[4]={1,1,1,1};float uv[2]={};};

class Context{
public:
    int width=0,height=0;
    GLenum matrixMode=GL_MODELVIEW;
    std::vector<Mat4> modelViewStack{Mat4{}},projectionStack{Mat4{}},textureStack{Mat4{}};
    PointerState vertex,texCoord{2,GL_FLOAT,0,nullptr,0,false},color{4,GL_UNSIGNED_BYTE,0,nullptr,0,false},normal;
    std::unordered_map<GLuint,BufferState> buffers;
    std::unordered_map<GLuint,TextureState> textures;
    std::map<GLuint,DisplayList> lists;
    GLuint recordingList=0;
    bool replaying=false;
    GLenum error=GL_NO_ERROR;
    GLuint nextBuffer=1,nextTexture=1,nextList=1,boundBuffer=0,boundTexture=0;
    uint64_t invalidVertexReads=0,diagnosticFrame=0,drawCalls=0;
    uint64_t orthographicDraws=0,clippedPrimitives=0,emittedVertices=0;
    // Draws skipped before touching any SceneKit state because their cached bounding box cannot
    // land in the camera frustum (chunks behind the camera or off to the side).
    uint64_t culledDraws=0,culledVertices=0;
    // Time spent inside draw() this frame, to tell the renderer's cost from the game's.
    double drawSeconds=0;
    // How many draws were served from the geometry cache this frame, and how many had to be built.
    uint64_t cacheHits=0,cacheMisses=0,cacheNoBuffer=0,cacheNoBytes=0,cacheStored=0;
    // Cost split inside a geometry miss: the per-vertex read/pack loop versus the SceneKit object
    // creation that follows it. Both are per frame work on the CPU, so they show up as stutter.
    double packSeconds=0;
    double scnSeconds=0;
    uint64_t packedVertices=0;
    // Materials are keyed on the fixed-function state, so a steady frame reuses them instead of
    // making SceneKit bind a fresh program twelve times a frame.
    std::unordered_map<uint64_t,SCNMaterial*> materialCache;
    double materialSeconds=0;
    double nodeSeconds=0;
    double preSeconds=0,missExtraSeconds=0,uniformSeconds=0,tailSeconds=0;
    // The rest of the GL emulation: display-list replay, texture uploads and buffer copies.
    double replaySeconds=0,uploadSeconds=0,bufferSeconds=0;
    uint64_t replayCalls=0,uploadCalls=0,bufferCalls=0;
    // Temporary: dumps every draw of a few frames so the submitted geometry can be inspected.
    int dumpFrames=0;
    bool dumpTriggered=false;
    // Only a launch argument turns the dump on; left off it used to cost three 100 ms frames.
    bool dumpRequested=false;
    // One-shot diagnostic for the first 2D draw, which only happens once the game reaches its HUD.
    bool orthoLogged=false;
    const char* currentStage="unknown";
    // 1 discards cut-out texels with a fragment shader modifier, 0 blends them away.
    int alphaTestMode=1;
    // 0 transforms and clips every vertex on the CPU, 1 hands the whole vertex stage to the GPU by
    // giving SceneKit the GL matrices and letting it do the transform, clipping and rasterisation.
    int vertexMode=0;
    // Bit per GL layer, so a single band can be isolated to find out what it draws.
    int bandMask=7;
    // glBlendFunc(GL_ZERO, GL_ONE_MINUS_SRC_COLOR) has no SceneKit equivalent, so the multiplier
    // texture is built on the CPU. One entry is enough: only the vignette uses this blend.
    SKTexture* darkenTexture=nil;
    uint64_t darkenTextureKey=0;
    bool stageDiagnostics=false;
    Vec4 currentColor{1,1,1,1},currentNormal{0,0,1,0},fogColor{0,0,0,1},globalAmbient{.2f,.2f,.2f,1},clearColorValue{0,0,0,1};
    // The clear colour the scene background currently shows, so it is only touched when it changes.
    Vec4 appliedClearColor{-1,-1,-1,-1};
    bool clearColorApplied=false;
    Vec4 appliedFogColor{-1,-1,-1,-1};
    float appliedFogStart=-1,appliedFogEnd=-1;
    GLenum appliedFogMode=0;
    bool fogApplied=false;
    float fogStart=0,fogEnd=1,fogDensity=1,clearDepthValue=1;
    GLenum fogMode=GL_EXP;
    LightState lights[2];
    GLenum blendSrc=GL_ONE,blendDst=GL_ZERO,depthFunc=GL_LESS,cullFace=GL_BACK,frontFace=GL_CCW,alphaFunc=GL_ALWAYS;
    float alphaRef=0,depthNear=0,depthFar=1,polygonFactor=0,polygonUnits=0;
    bool depthMask=true,colorMask[4]={true,true,true,true};
    GLint viewport[4]={0,0,0,0},scissor[4]={0,0,0,0};
    std::unordered_map<GLenum,bool> caps;

    SCNScene* outerScene=nil;
    SCNNode* cameraNode=nil;
    SKTexture* whiteTexture=nil;
    NSInteger layerCount=0;
    NSInteger drawSequence=0;
    // The frustum the CPU projects into. It must match the camera the host renders with.
    float cameraNear=0.1f,cameraFar=2000.0f,cameraFovDegrees=60.0f;
    std::vector<ClipVertex> sourceVertices,clippedVertices;
    // A frame stamp plus a geometry cache. Terrain VBOs only change when a chunk is rebuilt, yet the
    // old code re-read and re-packed every vertex into a fresh SCNGeometry on every frame. The cache
    // keys the packed geometry on the VBO identity and its upload generation, so a static chunk is
    // packed once and afterwards only its node transform changes.
    uint64_t frameStamp=0;
    struct CachedGeometry{SCNGeometry* geometry=nil;SCNMaterial* material=nil;NSInteger vertexCount=0;uint64_t lastFrame=0;uint64_t textureVersion=0;
        // Set when the material draws a multiply overlay instead of the plain texture, so a texture
        // refresh rebuilds the overlay rather than the sprite.
        bool overlay=false;
        // The draw's UVs were split into tiles; its material clamps instead of repeating.
        bool tiledUvs=false;
        // The lighting uniforms and the fog uniforms are only pushed when they really change. Doing
        // it on every draw meant a dozen key-value-coded sets per draw, fifty draws a frame. Every
        // uniform carries its own bound value: a camera turn only rewrites the light positions and
        // the model-view instead of rebinding ambient and diffuse with it.
        uint64_t lightSignature=~0ull;
        float lightMatrix[16]{};
        bool lightsBound=false;
        float boundLightingFlag=-1;
        Vec4 boundAmbient{},boundLightPos[2]{},boundLightAmbient[2]{},boundLightDiffuse[2]{};
        // 0 means "not bound yet", ~0ull means "bound as fog off".
    uint64_t fogSignature=0;
        float boundFogMode=-1,boundFogStart=0,boundFogEnd=0,boundFogDensity=0;
        Vec4 boundFogColor{};
        // Geometry-space bounding box of the packed vertices. A node whose box lies completely
        // outside one of the five clip planes is skipped before uniforms and node state are written.
        float boundsMin[3]{0,0,0},boundsMax[3]{0,0,0};
        bool boundsValid=false;
        // False when the geometry modifier was left off because its fog factor is zero over the whole
        // box: the shader would mix nothing, so a stock SceneKit material gives the same pixels
        // without the custom shader path.
        bool fogAttached=false;
    };
    std::unordered_map<DrawKey,CachedGeometry,DrawKeyHash> geometryCache;
    // Nodes are pooled and reused, never removed: SceneKit keeps the geometry resident, and the
    // host only has to re-render it. A node is hidden at the start of a frame and shown when drawn.
    std::vector<SCNNode*> nodePool;
    // Mirror of what each pooled node currently holds. Reading it back from SceneKit is a property
    // call per draw, and a setter invalidates part of the render list, so the comparison is done
    // here instead. geometry is only ever compared, never dereferenced.
    struct NodeState{SCNGeometry* geometry=nullptr;SCNMatrix4 transform{};NSInteger order=NSIntegerMin;bool hidden=true;};
    std::vector<NodeState> nodeStates;
    size_t nodeCursor=0;
    // One SCNTransaction per frame, so the host never renders a half-updated scene.
    bool transactionOpen=false;

    bool initialize(int w,int h){
        width=w;height=h;
        std::vector<uint8_t> white={255,255,255,255};
        whiteTexture=makeTexture(1,1,white);
        beginFrame();
        NSLog(@"MCPE_SCENE_GPU initialized SpriteKit + SceneKit size=%dx%d",width,height);
        return whiteTexture!=nil;
    }
    void resize(int w,int h){
        width=std::max(1,w);height=std::max(1,h);
    }
    Mat4& matrix(){return matrixMode==GL_PROJECTION?projectionStack.back():(matrixMode==GL_TEXTURE?textureStack.back():modelViewStack.back());}
    std::vector<Mat4>& stack(){return matrixMode==GL_PROJECTION?projectionStack:(matrixMode==GL_TEXTURE?textureStack:modelViewStack);}

    SKTexture* makeTexture(int w,int h,const std::vector<uint8_t>& pixels){
        if(w<=0||h<=0||pixels.size()<(size_t)w*h*4)return nil;
        // EXPERIMENT: 128x128 textures sample as flat white in the 2D band; try an upscaled copy.
        if(w==128&&h==128){
            std::vector<uint8_t> wide((size_t)256*256*4);
            for(int y=0;y<256;y++)for(int x=0;x<256;x++){
                const uint8_t* s=&pixels[((size_t)(y/2)*128+(x/2))*4];
                uint8_t* d=&wide[((size_t)y*256+x)*4];
                d[0]=s[0];d[1]=s[1];d[2]=s[2];d[3]=s[3];
            }
            return makeTexture(256,256,wide);
        }
        NSData* data=[NSData dataWithBytes:pixels.data() length:(NSUInteger)w*h*4];
        CGColorSpaceRef space=CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef provider=CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        CGBitmapInfo bitmapInfo=(CGBitmapInfo)kCGImageAlphaLast|(CGBitmapInfo)kCGBitmapByteOrder32Big;
        CGImageRef image=CGImageCreate(w,h,8,32,(size_t)w*4,space,bitmapInfo,provider,nullptr,false,kCGRenderingIntentDefault);
        SKTexture* result=image?[SKTexture textureWithCGImage:image]:nil;
        // A texture created from a CGImage carries no mip chain, and the material's mipFilter alone
        // cannot sample one: the texture has to ask for it. Without this the 256x256 atlas is point
        // sampled at every distance, which is the shimmering moire on the sand and the speckled
        // leaves.
        if(result&&w>=64&&h>=64&&(w&(w-1))==0&&(h&(h-1))==0)result.usesMipmaps=YES;
        if(image)CGImageRelease(image);
        if(provider)CGDataProviderRelease(provider);
        if(space)CGColorSpaceRelease(space);
        return result;
    }
    // The game re-uploads its animated atlas a dozen times a frame. Rebuilding the SKTexture for
    // every one of those uploads - CGImage, SKTexture, GPU upload, mip chain - cost about ten
    // milliseconds of every frame, which is the stutter that is left once the drawing itself is
    // cheap. The pixels stay current; the texture object catches up at roughly 8 Hz, which still
    // keeps the water and lava tiles animated but keeps the upload off most frames, and small
    // textures are never delayed.
    double lastLargeTextureBuild=0;
    void ensureTexture(TextureState& texture){
        if(!texture.dirty&&texture.texture)return;
        const size_t texels=(size_t)texture.width*(size_t)texture.height;
        const bool large=texels>=64*64;
        const double now=NSDate.timeIntervalSinceReferenceDate;
        if(large&&texture.texture&&now-lastLargeTextureBuild<0.12)return;
        if(large)lastLargeTextureBuild=now;
        SKTexture* rebuilt=makeTexture(texture.width,texture.height,texture.pixels);
        if(rebuilt)texture.texture=rebuilt;
        texture.dirty=false;
        // The version only moves when the texture really changed, so a material or a chunk that did
        // not need a refresh keeps its cache entry instead of being rebuilt every frame.
        texture.version++;
    }
    // A block face spans a whole 16x16 tile of the atlas, so its outermost sample lands exactly on
    // the tile border and the point sampler rounds it into the next tile - and the atlas stores its
    // unused texels as transparent black. That is the one pixel dark frame around every sand block,
    // and the mip chain spreads the same black further at distance. The colour of every transparent
    // texel is therefore filled in from its opaque neighbours (alpha untouched, so cut-out still
    // drops it): whatever a neighbouring tile bleeds in is a block colour now, not black.
    // Runs once per full upload, ~65k texels, and never on the per-frame path.
    void bleedTransparentTexels(TextureState& texture){
        const int w=texture.width,h=texture.height;
        std::vector<uint8_t>& pixels=texture.pixels;
        if(w<=0||h<=0||pixels.size()<(size_t)w*h*4)return;
        bool transparent=false;
        for(size_t index=3;index<pixels.size();index+=4)if(!pixels[index]){transparent=true;break;}
        // Mean colour of the opaque texels, logged once per upload: it says at a glance whether a
        // texture that should arrive white (the cloud sheet) really did.
        auto logMean=[&](int filled){
            if(!stageDiagnostics)return;
            double red=0,green=0,blue=0;size_t opaque=0;
            for(size_t index=0;index+3<pixels.size();index+=4)if(pixels[index+3]){red+=pixels[index];green+=pixels[index+1];blue+=pixels[index+2];opaque++;}
            NSLog(@"MCPE_BLEED texture=%dx%d filled=%d opaque=%lu mean=[%.0f %.0f %.0f]",w,h,filled,(unsigned long)opaque,
                  opaque?red/opaque:0,opaque?green/opaque:0,opaque?blue/opaque:0);
        };
        if(!transparent){logMean(0);return;}
        std::vector<uint8_t> source=pixels;
        const int ox[4]={-1,1,0,0},oy[4]={0,0,-1,1};
        int filled=0;
        // Two passes reach two texels deep, which covers the filter footprint of one block face.
        for(int pass=0;pass<2;pass++){
            for(int y=0;y<h;y++)for(int x=0;x<w;x++){
                const size_t index=((size_t)y*w+x)*4;
                if(pixels[index+3])continue;
                int red=0,green=0,blue=0,count=0;
                for(int neighbour=0;neighbour<4;neighbour++){
                    const int nx=x+ox[neighbour],ny=y+oy[neighbour];
                    if(nx<0||ny<0||nx>=w||ny>=h)continue;
                    const size_t other=((size_t)ny*w+nx)*4;
                    if(!source[other+3])continue;
                    red+=source[other];green+=source[other+1];blue+=source[other+2];count++;
                }
                if(!count)continue;
                pixels[index]=(uint8_t)(red/count);
                pixels[index+1]=(uint8_t)(green/count);
                pixels[index+2]=(uint8_t)(blue/count);
                if(pass==1)filled++;
            }
            source=pixels;
        }
        logMean(filled);
    }
    // Content stamp of a vertex buffer.
    // carries the same data keeps the previous generation, so the geometry cache still hits.
    // Large buffers are the chunk VBOs, which only change when a chunk is rebuilt: hashing several
    // megabytes every frame would cost more than the rebuild it saves.
    uint64_t bufferStamp(BufferState& buffer){
        if(!buffer.dirty)return buffer.generation;
        buffer.dirty=false;
        if(buffer.bytes.size()>((size_t)1<<19)){buffer.generation++;return buffer.generation;}
        uint64_t hash=1469598103934665603ull;
        const uint8_t* bytes=buffer.bytes.data();
        size_t size=buffer.bytes.size(),index=0;
        for(;index+8<=size;index+=8){
            uint64_t word;
            std::memcpy(&word,bytes+index,8);
            hash=(hash^word)*1099511628211ull;
        }
        for(;index<size;index++)hash=(hash^bytes[index])*1099511628211ull;
        if(hash!=buffer.contentHash||buffer.generation==0){buffer.contentHash=hash;buffer.generation++;}
        return buffer.generation;
    }
    SKTexture* cutoutTexture(TextureState& texture,float reference){
        if(texture.cutout&&texture.cutoutSignature==texture.alphaSignature&&texture.cutoutReference==reference)return texture.cutout;
        if(texture.width<=0||texture.height<=0||texture.pixels.empty())return texture.texture;
        const uint8_t threshold=(uint8_t)std::max(0.0f,std::min(255.0f,reference*255.0f));
        std::vector<uint8_t> binary(texture.pixels.size(),0);
        for(size_t index=0;index+3<texture.pixels.size();index+=4){
            if(texture.pixels[index+3]<=threshold)continue;
            binary[index]=texture.pixels[index];
            binary[index+1]=texture.pixels[index+1];
            binary[index+2]=texture.pixels[index+2];
            binary[index+3]=255;
        }
        // The atlas samples with GL_LINEAR, so the texel just outside a sprite is averaged into the
        // edge pixels. In these atlases that outside texel is stored as black, which is why every
        // leaf and plant got a black rim. The colour of a dropped texel is therefore filled in from
        // its opaque neighbours (the usual alpha bleed), so the filter has the sprite's own colour to
        // interpolate and the silhouette stays clean. Alpha stays 0, so the texel is still cut away.
        const int w=texture.width,h=texture.height;
        std::vector<uint8_t> filled=binary;
        for(int y=0;y<h;y++)for(int x=0;x<w;x++){
            size_t index=((size_t)y*w+x)*4;
            if(binary[index+3])continue;
            int red=0,green=0,blue=0,count=0;
            const int ox[4]={-1,1,0,0},oy[4]={0,0,-1,1};
            for(int neighbour=0;neighbour<4;neighbour++){
                int nx=x+ox[neighbour],ny=y+oy[neighbour];
                if(nx<0||ny<0||nx>=w||ny>=h)continue;
                size_t other=((size_t)ny*w+nx)*4;
                if(!binary[other+3])continue;
                red+=binary[other];green+=binary[other+1];blue+=binary[other+2];count++;
            }
            if(!count)continue;
            filled[index]=(uint8_t)(red/count);
            filled[index+1]=(uint8_t)(green/count);
            filled[index+2]=(uint8_t)(blue/count);
            filled[index+3]=0;
        }
        binary.swap(filled);
        if(stageDiagnostics){
            size_t kept=0;
            for(size_t index=3;index<binary.size();index+=4)if(binary[index])kept++;
            NSLog(@"MCPE_CUTOUT texture=%dx%d reference=%.3f keep=%lu drop=%lu",w,h,reference,(unsigned long)kept,(unsigned long)(binary.size()/4-kept));
        }
        texture.cutout=makeTexture(w,h,binary);
        texture.cutoutVersion=texture.version;
        texture.cutoutSignature=texture.alphaSignature;
        texture.cutoutReference=reference;
        return texture.cutout?texture.cutout:texture.texture;
    }
    // GL blends GL_DST_COLOR * GL_SRC_COLOR as "2 * source * destination". SceneKit only has a plain
    // multiply, so the factor of two, the glColor and the alpha test are all folded into a copy of
    // the texture and the draw is multiplied with it. Everything the alpha test would have discarded
    // becomes neutral white, so a discarded texel multiplies the destination by one and changes
    // nothing - that is the multiply-pipeline equivalent of a discard.
    SKTexture* overlayTexture(TextureState& texture,float scale,bool masked,float reference){
        // Keyed on the alpha stamp rather than the texture version: the destroy-stage tiles that use
        // this are static, and an animated atlas bumps its version twelve times a frame, which would
        // rebuild this 256x256 copy on every frame the player is holding a block.
        uint64_t key=(uint64_t)texture.alphaSignature<<17^(uint64_t)(scale*512.0f)<<3^(masked?1ull:0ull);
        if(texture.overlay&&texture.overlayKey==key)return texture.overlay;
        int w=texture.width,h=texture.height;
        if(w<=0||h<=0||texture.pixels.size()<(size_t)w*h*4)return nil;
        const uint8_t threshold=(uint8_t)std::max(0.0f,std::min(255.0f,reference*255.0f));
        std::vector<uint8_t> scaled(texture.pixels.size(),255);
        for(size_t index=0;index+3<texture.pixels.size();index+=4){
            if(masked&&texture.pixels[index+3]<=threshold)continue;
            for(int channel=0;channel<3;channel++){
                float value=texture.pixels[index+channel]/255.0f*scale*255.0f;
                scaled[index+channel]=(uint8_t)std::max(0.0f,std::min(255.0f,value));
            }
            scaled[index+3]=255;
        }
        texture.overlay=makeTexture(w,h,scaled);
        texture.overlayKey=key;
        texture.overlaySignature=texture.alphaSignature;
        return texture.overlay?texture.overlay:texture.texture;
    }
    // The SCNScene is created once and kept for the lifetime of the context, so the host
    // (WKInterfaceSCNScene) always holds the same instance and only its contents change.
    void beginFrame(){
        if(!outerScene){
            outerScene=[SCNScene scene];
            // A plain SceneKit perspective camera. projectionTransform is deliberately NOT used:
            // on watchOS a host whose pointOfView carries a custom projection transform draws the
            // background but no geometry, while the same geometry rendered through a native
            // camera appears correctly. The GL projection is therefore applied on the CPU instead.
            SCNCamera* camera=[SCNCamera camera];
            camera.fieldOfView=cameraFovDegrees;
            camera.zNear=cameraNear;
            camera.zFar=cameraFar;
            cameraNode=[SCNNode node];
            cameraNode.camera=camera;
            cameraNode.position=SCNVector3Make(0,0,0);
            [outerScene.rootNode addChildNode:cameraNode];
        }
        // SceneKit draws on its own thread at 30 Hz while the frame below is being rewritten node by
        // node. Without a transaction it can catch that half-updated scene - new geometry next to
        // stale transforms - and presents it, which is the flicker. One transaction per frame makes
        // the host see either the previous frame or the finished one, never the middle.
        if(!transactionOpen){
            [SCNTransaction begin];
            [SCNTransaction setDisableActions:YES];
            transactionOpen=true;
        }
        outerScene.background.contents=[SKColor colorWithRed:clearColorValue.x green:clearColorValue.y blue:clearColorValue.z alpha:clearColorValue.w];
        // Start every frame without fog; a fogged draw re-enables it below. A far end distance is
        // the safe way to switch it off, since a zero-length range makes the fog factor undefined.
        outerScene.fogStartDistance=0;
        outerScene.fogEndDistance=1.0e9;
        outerScene.fogDensityExponent=1;
        frameStamp++;
        // The node cursor restarts, but nothing is hidden here: last frame's nodes stay on screen and
        // are overwritten one by one as the new frame is built. Hiding the whole pool first left the
        // scene empty for the ~30 ms a frame takes to build, and the host renders at 30 fps in the
        // meantime - that is what looked like constant flashing. Surplus nodes are hidden in
        // finishFrame(), once the frame is complete.
        nodeCursor=0;
        if(geometryCache.size()>512){
            for(auto iterator=geometryCache.begin();iterator!=geometryCache.end();){
                if(iterator->second.lastFrame+6<frameStamp)iterator=geometryCache.erase(iterator);
                else ++iterator;
            }
        }
        releaseLayers();
        invalidVertexReads=0;drawCalls=0;diagnosticFrame++;
        orthographicDraws=0;clippedPrimitives=0;emittedVertices=0;drawSeconds=0;
        culledDraws=0;culledVertices=0;
    packSeconds=0;scnSeconds=0;packedVertices=0;materialSeconds=0;nodeSeconds=0;
    preSeconds=0;missExtraSeconds=0;uniformSeconds=0;tailSeconds=0;
        cacheHits=0;cacheMisses=0;cacheNoBuffer=0;cacheNoBytes=0;cacheStored=0;
        replaySeconds=0;uploadSeconds=0;bufferSeconds=0;replayCalls=0;uploadCalls=0;bufferCalls=0;
        if(dumpFrames>0)dumpFrames--;
    }

    // Starts a new band. The cached nodes stay in the scene and are hidden instead of removed, so
    // SceneKit can keep their geometry resident between frames.
    void releaseLayers(){
        layerCount=0;drawSequence=0;
    }

    // A GL layer is expressed as a renderingOrder band rather than a separate scene: the host
    // renders one scene, so depth clears between layers become order bands.
    void newLayer(){
        layerCount++;
        drawSequence=0;
    }
    void ensureLayer(){if(!outerScene)beginFrame();}
    void clear(GLbitfield mask){
        if(mask&GL_COLOR_BUFFER_BIT){
            // A colour clear starts a new pass, so the band/order counters restart. The nodes stay
            // visible and are reused, which keeps the host from ever presenting a half-built frame.
            nodeCursor=0;
            releaseLayers();
            // The background is the GL clear colour, taken at clear time rather than at frame start:
            // reading it at frame start used the previous frame's colour and flashed the old
            // background for one frame on every screen change.
            if(!clearColorApplied||std::memcmp(&appliedClearColor,&clearColorValue,sizeof(Vec4))!=0){
                appliedClearColor=clearColorValue;
                clearColorApplied=true;
                outerScene.background.contents=[SKColor colorWithRed:clearColorValue.x green:clearColorValue.y blue:clearColorValue.z alpha:clearColorValue.w];
            }
        }
        if(mask&GL_DEPTH_BUFFER_BIT)newLayer();
    }

    // Called once the frame is fully built: whatever the frame did not draw is hidden, so geometry
    // from an earlier frame can never linger on screen.
    void finishFrame(){
        for(size_t index=nodeCursor;index<nodePool.size();index++){
            SCNNode* node=nodePool[index];
            if(!nodeStates[index].hidden)node.hidden=YES;
            nodeStates[index].hidden=true;
        }
        if(transactionOpen){
            [SCNTransaction commit];
            transactionOpen=false;
        }
    }

    // Projects a view-space point into the camera's own view space, so a native SceneKit camera
    // can rasterize it. The GL projection matrix decides the screen position; the distance is
    // kept at the real view depth so SceneKit's depth buffer and fog see what GL would have seen.
    //
    // Because the vertex is placed on the ray through its NDC position at that distance, the
    // camera's own perspective divide reproduces the GL NDC coordinates exactly, whatever fov,
    // aspect or near/far the game asked for.
    Vec4 projectToCamera(const Vec4& view,const Vec4& clip,bool orthographic,float tanHalfFov,float aspect,float minimumDistance,float maximumDistance){
        float inverse=clip.w>0.000001f?1.0f/clip.w:0.0f;
        float ndcX=clip.x*inverse,ndcY=clip.y*inverse;
        float distance;
        if(orthographic){
            // 2D layers must stay in front of the fog, so they are packed into a thin band just
            // beyond the near plane instead of being pushed out to their real ortho depth.
            float depth=clampf(clip.z*inverse*0.5f+0.5f,0,1);
            distance=minimumDistance+depth*0.8f;
        }else{
            distance=clampf(-view.z,minimumDistance,maximumDistance);
        }
        return{ndcX*distance*tanHalfFov*aspect,ndcY*distance*tanHalfFov,-distance,1};
    }

    // Linear interpolation of every attribute, used when a primitive is clipped.
    static ClipVertex lerpVertex(const ClipVertex& a,const ClipVertex& b,float t){
        ClipVertex result;
        result.view.x=a.view.x+(b.view.x-a.view.x)*t;
        result.view.y=a.view.y+(b.view.y-a.view.y)*t;
        result.view.z=a.view.z+(b.view.z-a.view.z)*t;
        result.view.w=1;
        for(int index=0;index<3;index++)result.normal[index]=a.normal[index]+(b.normal[index]-a.normal[index])*t;
        for(int index=0;index<4;index++)result.color[index]=a.color[index]+(b.color[index]-a.color[index])*t;
        for(int index=0;index<2;index++)result.uv[index]=a.uv[index]+(b.uv[index]-a.uv[index])*t;
        return result;
    }

    ResolvedAttribute resolveAttribute(const PointerState& state,int components){
        ResolvedAttribute result;
        result.enabled=state.enabled;
        result.type=state.type;
        result.components=components;
        result.stride=state.stride?state.stride:components*componentSize(state.type);
        result.pointer=(const uint8_t*)state.pointer;
        result.bufferBacked=state.buffer!=0;
        if(result.bufferBacked){
            auto iterator=buffers.find(state.buffer);
            if(iterator!=buffers.end()){
                result.bufferData=iterator->second.bytes.data();
                result.bufferSize=iterator->second.bytes.size();
            }
        }
        return result;
    }
    const uint8_t* bytesForResolved(const ResolvedAttribute& attribute,GLint index,GLsizei dataSize){
        size_t offset=(size_t)(intptr_t)attribute.pointer+(size_t)index*(size_t)attribute.stride;
        if(attribute.bufferBacked){
            if(offset+(size_t)dataSize>attribute.bufferSize){invalidVertexReads++;return nullptr;}
            return attribute.bufferData+offset;
        }
        if(!attribute.pointer)return nullptr;
        return attribute.pointer+(size_t)index*(size_t)attribute.stride;
    }

    // OpenGL ES 1 fixed-function lighting is evaluated per vertex, so it is baked on the CPU
    // exactly like the software rasterizer did, instead of needing a custom vertex shader.
    // Not const: caps[] uses operator[], which would insert into the map.
    Vec4 litColor(const Vec4& base,const Vec4& viewPosition,const Vec4& normal,bool lightingEnabled,bool light0Enabled,bool light1Enabled){
        if(!lightingEnabled)return base;
        Vec4 n=normalized3(modelViewStack.back()*normal);
        Vec4 light=globalAmbient;
        for(int index=0;index<2;index++){
            if(index==0?!light0Enabled:!light1Enabled)continue;
            Vec4 direction=lights[index].position;
            if(direction.w!=0)direction={direction.x-viewPosition.x,direction.y-viewPosition.y,direction.z-viewPosition.z,0};
            direction=normalized3(direction);
            float diffuse=std::max(0.f,n.x*direction.x+n.y*direction.y+n.z*direction.z);
            light=light+lights[index].ambient+lights[index].diffuse*diffuse;
        }
        Vec4 result=base*light;
        result.x=clampf(result.x,0,1);result.y=clampf(result.y,0,1);
        result.z=clampf(result.z,0,1);result.w=clampf(result.w,0,1);
        return result;
    }

    // Fog is applied after the texture multiply, so it cannot be folded into the vertex colour the
    // game uploaded - but it can be folded into the colour this renderer builds. SCNScene's own fog
    // is NOT used: it is scene wide, so the last draw to touch it decided the fog of every node in
    // the frame. That is why the cloud layer (drawn with its own, much further fog range) came out
    // tinted by the terrain fog instead of staying white. Here each draw keeps its own start, end,
    // density and colour, evaluated per vertex on the way into the geometry.
    bool fogEnabled()const{
        auto iterator=caps.find(GL_FOG);
        return iterator!=caps.end()&&iterator->second;
    }
    // Same arithmetic as the shader version below, used by the CPU vertex path.
    float fogFactor(float depth)const{
        if(fogMode==GL_LINEAR){
            if(fogEnd<=fogStart)return depth>=fogEnd?1.0f:0.0f;
            return clampf((depth-fogStart)/(fogEnd-fogStart),0.0f,1.0f);
        }
        const float distance=fogMode==GL_EXP2?depth*depth:depth;
        return clampf(1.0f-std::exp(-fogDensity*distance),0.0f,1.0f);
    }
    void bindFogUniforms(SCNGeometry* geometry){
        [geometry setValue:@(fogMode==GL_LINEAR?1.0f:(fogMode==GL_EXP2?3.0f:2.0f)) forKey:@"mcpFogMode"];
        [geometry setValue:@(fogStart) forKey:@"mcpFogStart"];
        [geometry setValue:@(fogEnd) forKey:@"mcpFogEnd"];
        [geometry setValue:@(fogDensity) forKey:@"mcpFogDensity"];
        [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(fogColor.x,fogColor.y,fogColor.z,1)] forKey:@"mcpFogColor"];
    }
    // The fog values only change when the game changes them, which is a few times a second at most.
    // Packing them into one comparable number keeps the key-value-coded upload off the hot path.
    // The colour is compared at 1/16 steps: the fog brightness is interpolated every frame and a
    // one-unit drift is invisible, but it would otherwise rebuild the world on every frame.
    uint64_t fogSignature()const{
        auto iterator=caps.find(GL_FOG);
        if(iterator==caps.end()||!iterator->second)return ~0ull;
        auto quantize=[](float value,float scale)->uint64_t{
            int step=(int)(value*scale);
            if(step<0)return 0;
            return step>1023?1023:(uint64_t)step;
        };
        const uint64_t mode=fogMode==GL_LINEAR?1ull:(fogMode==GL_EXP2?3ull:2ull);
        const uint64_t start=quantize(fogStart,4.0f),end=quantize(fogEnd,4.0f),density=quantize(fogDensity,500.0f);
        const uint64_t red=quantize(fogColor.x,16.0f),green=quantize(fogColor.y,16.0f),blue=quantize(fogColor.z,16.0f);
        return mode|(start<<2)|(end<<12)|(density<<22)^(red<<32)^(green<<42)^(blue<<52);
    }

    SCNGeometrySource* geometrySource(NSData* data,SCNGeometrySourceSemantic semantic,NSInteger count,NSInteger components){
        return[SCNGeometrySource geometrySourceWithData:data semantic:semantic vectorCount:count floatComponents:YES componentsPerVector:components bytesPerComponent:sizeof(float) dataOffset:0 dataStride:components*sizeof(float)];
    }
    // glBlendFunc(GL_ZERO, GL_ONE_MINUS_SRC_COLOR) darkens the frame by the source colour. SceneKit
    // has no such mode, so the texture is turned into the multiplier 1 - colour * texture and drawn
    // with SCNBlendModeMultiply, which reproduces the blend exactly.
    SKTexture* makeDarkenTexture(const TextureState& texture){
        uint64_t key=(uint64_t)boundTexture<<32
            |(uint64_t)(clampf(currentColor.x,0,1)*255)<<24
            |(uint64_t)(clampf(currentColor.y,0,1)*255)<<16
            |(uint64_t)(clampf(currentColor.z,0,1)*255)<<8
            |(uint64_t)(clampf(currentColor.w,0,1)*255);
        if(darkenTexture&&key==darkenTextureKey)return darkenTexture;
        int w=texture.width,h=texture.height;
        if(w<=0||h<=0||texture.pixels.size()<(size_t)w*h*4)return nil;
        std::vector<uint8_t> multiplied(texture.pixels.size());
        float red=clampf(currentColor.x,0,1),green=clampf(currentColor.y,0,1),blue=clampf(currentColor.z,0,1);
        for(size_t index=0;index+3<texture.pixels.size();index+=4){
            multiplied[index]=(uint8_t)(255.0f*(1.0f-texture.pixels[index]/255.0f*red));
            multiplied[index+1]=(uint8_t)(255.0f*(1.0f-texture.pixels[index+1]/255.0f*green));
            multiplied[index+2]=(uint8_t)(255.0f*(1.0f-texture.pixels[index+2]/255.0f*blue));
            multiplied[index+3]=255;
        }
        darkenTexture=makeTexture(w,h,multiplied);
        darkenTextureKey=key;
        return darkenTexture;
    }

    // A material carries the whole fixed-function state: texture, filters, wrap, blend, depth and
    // culling. Building one per draw made SceneKit resolve a program binding twelve times a frame
    // for the stream draws alone, which is pure CPU. The same state keeps the same material.
    uint64_t materialSignature(bool hasTexture,bool orthographic,bool darken,bool overlay,TextureState* texture,bool tiledUvs){
        uint64_t hash=1469598103934665603ull;
        auto mix=[&hash](uint64_t value){hash=(hash^value)*1099511628211ull;};
        mix(hasTexture?1:0);mix((uint64_t)boundTexture);mix(texture?(uint64_t)texture->version:0ull);
        mix(orthographic?1:0);mix(darken?1:0);mix(overlay?1:0);mix(tiledUvs?1:0);
        // glColor only decides the colour when no per-vertex colour array is bound (or when the
        // colour is baked into a multiplier texture). Otherwise the tint arrives in the vertex
        // colours, and keying the material on the stale glColor made every distinct glColor value
        // - the GUI sets one before nearly every draw - allocate another SCNMaterial for the same
        // texture and state. Sharing one material per texture and state keeps SceneKit's material
        // and texture bindings stable and removes redundant material switches from every frame.
        const bool colourFromState=!color.enabled||darken||overlay;
        mix(colourFromState?1:0);
        if(colourFromState){
            mix((uint64_t)(clampf(currentColor.x,0,1)*255));mix((uint64_t)(clampf(currentColor.y,0,1)*255));
            mix((uint64_t)(clampf(currentColor.z,0,1)*255));mix((uint64_t)(clampf(currentColor.w,0,1)*255));
        }
        mix(caps[GL_BLEND]?1:0);mix((uint64_t)blendSrc);mix((uint64_t)blendDst);
        mix(caps[GL_DEPTH_TEST]?1:0);mix((uint64_t)depthFunc);mix(depthMask?1:0);
        mix(caps[GL_CULL_FACE]?1:0);mix((uint64_t)cullFace);
        mix(caps[GL_ALPHA_TEST]?1:0);mix((uint64_t)alphaFunc);mix((uint64_t)(alphaRef*255));
        mix((uint64_t)(colorMask[0]?1:0)|(uint64_t)(colorMask[1]?2:0)|(uint64_t)(colorMask[2]?4:0)|(uint64_t)(colorMask[3]?8:0));
        mix((uint64_t)layerCount);
        if(hasTexture){
            auto iterator=textures.find(boundTexture);
            if(iterator!=textures.end()){
                mix((uint64_t)iterator->second.magFilter);mix((uint64_t)iterator->second.minFilter);
                mix((uint64_t)iterator->second.wrapS);mix((uint64_t)iterator->second.wrapT);
                mix((uint64_t)iterator->second.alphaSignature);
            }
        }
        return hash;
    }
    SCNMaterial* cachedMaterial(bool hasTexture,TextureState* texture,bool orthographic,bool darken,bool tiledUvs){
        const bool overlay=caps[GL_BLEND]&&blendSrc==GL_DST_COLOR&&blendDst==GL_SRC_COLOR;
        const uint64_t signature=materialSignature(hasTexture,orthographic,darken,overlay,texture,tiledUvs);
        auto iterator=materialCache.find(signature);
        if(iterator!=materialCache.end())return iterator->second;
        materialSeconds-=NSDate.timeIntervalSinceReferenceDate;
        SCNMaterial* created=makeMaterial(hasTexture,texture,orthographic,darken,tiledUvs);
        materialSeconds+=NSDate.timeIntervalSinceReferenceDate;
        if(materialCache.size()>128)materialCache.clear();
        materialCache[signature]=created;
        return created;
    }

    SCNMaterial* makeMaterial(bool hasTexture,TextureState* texture,bool orthographic,bool darken,bool tiledUvs){
        SCNMaterial* material=[SCNMaterial material];
        // Unlit: lighting is already baked into the vertex colours on the CPU.
        material.lightingModelName=SCNLightingModelConstant;
        // "2 * source * destination" - see overlayTexture(). The colour that goes with the blend is
        // baked into the overlay, so the vertex colour must not be applied a second time.
        const bool overlay=caps[GL_BLEND]&&blendSrc==GL_DST_COLOR&&blendDst==GL_SRC_COLOR;
        if(darken&&hasTexture&&texture){
            SKTexture* multiplier=makeDarkenTexture(*texture);
            material.diffuse.contents=multiplier?multiplier:whiteTexture;
        }else if(overlay&&hasTexture&&texture){
            SKTexture* multiplied=overlayTexture(*texture,2.0f*clampf(currentColor.x,0,1),caps[GL_ALPHA_TEST],alphaRef);
            material.diffuse.contents=multiplied?multiplied:whiteTexture;
        }else if(overlay){
            // An untextured "2 * source * destination" overlay - the block selection highlight is
            // exactly this: glDisable(GL_TEXTURE_2D), colour 0.65, blend (DST_COLOR, SRC_COLOR).
            // There is no texel to fold the factor into, so the multiplier is the colour itself.
            // Mapping it onto alpha blending instead painted a 65% grey sheet over the block, which
            // is the "the selected block turns grey" report.
            material.diffuse.contents=[SKColor colorWithRed:clampf(2.0f*currentColor.x,0,1)
                                                      green:clampf(2.0f*currentColor.y,0,1)
                                                       blue:clampf(2.0f*currentColor.z,0,1)
                                                      alpha:1];
        }else{
            material.diffuse.contents=hasTexture?texture->texture:whiteTexture;
        }
        if(hasTexture){
            BOOL linear=texture->magFilter==GL_LINEAR;
            material.diffuse.magnificationFilter=linear?SCNFilterModeLinear:SCNFilterModeNearest;
            // The world is drawn at 374x446 device pixels but the terrain atlas is 256x256 of 16x16
            // tiles, so a distant block face covers less than one texel: point sampling turns that
            // into the shimmering moire pattern that shows up whenever the frame rate drops. A mip
            // chain removes it. Only textures that are large and power of two get one; the 1x1 and
            // odd sized helpers have nothing to gain.
            const int textureWidth=texture->width,textureHeight=texture->height;
            const bool powerOfTwo=textureWidth>=64&&textureHeight>=64
                &&(textureWidth&(textureWidth-1))==0&&(textureHeight&(textureHeight-1))==0;
            material.diffuse.minificationFilter=(texture->minFilter==GL_LINEAR||powerOfTwo)?SCNFilterModeLinear:SCNFilterModeNearest;
            material.diffuse.mipFilter=powerOfTwo?SCNFilterModeLinear:SCNFilterModeNone;
            material.diffuse.wrapS=(texture->wrapS==GL_CLAMP_TO_EDGE||tiledUvs)?SCNWrapModeClamp:SCNWrapModeRepeat;
            material.diffuse.wrapT=(texture->wrapT==GL_CLAMP_TO_EDGE||tiledUvs)?SCNWrapModeClamp:SCNWrapModeRepeat;
        }
        // A depth clear between GL layers cannot be reproduced inside a single SceneKit pass, so
        // a later band must not be rejected by the depth an earlier band wrote. The 2D layers need
        // no depth at all: their elements are drawn in submission order at one flat distance.
        bool bandAfterDepthClear=layerCount>1;
        material.readsFromDepthBuffer=caps[GL_DEPTH_TEST]&&depthFunc!=GL_ALWAYS&&!orthographic&&!bandAfterDepthClear;
        material.writesToDepthBuffer=depthMask&&!orthographic;
        // The 2D projection flips y (top=0, bottom=height), so its node transform has a negative
        // y scale and the winding of every GUI quad is reversed. Culling would then drop the whole
        // layer, so 2D bands are always two-sided.
        material.doubleSided=!caps[GL_CULL_FACE]||orthographic;
        if(orthographic){
            // Put the 2D band in the opaque pass, ordered after the world by renderingOrder. As a
            // transparent object SceneKit sorts it purely by depth, which is not what GL's layer
            // order means.
            material.writesToDepthBuffer=YES;
            material.readsFromDepthBuffer=NO;
        }
        material.cullMode=cullFace==GL_FRONT?SCNCullModeFront:SCNCullModeBack;
        // 2D draws with the alpha test on are cut out with alpha blending and sample the uploaded
        // texture directly. The binarised texture copy the world uses never appeared in the
        // pure-2D frames on the watch - the whole menu (title, labels, buttons) came out in flat
        // vertex colours with the background a single stretched tile - while the texture straight
        // from the upload always rendered (the world HUD and the first menu capture). With alpha
        // blending opaque texels still replace what is behind them and transparent ones write
        // nothing, which is what GL gets from glAlphaFunc plus a blend-off write.
        const bool orthoCutout=orthographic&&caps[GL_ALPHA_TEST]&&alphaFunc==GL_GREATER&&hasTexture&&!darken&&!overlay;
        if(overlay)material.blendMode=SCNBlendModeMultiply;
        else if(!caps[GL_BLEND])material.blendMode=orthoCutout?SCNBlendModeAlpha:SCNBlendModeReplace;
        else if(darken)material.blendMode=SCNBlendModeMultiply;
        else if(blendDst==GL_ONE)material.blendMode=SCNBlendModeAdd;
        else if(blendDst==GL_ZERO&&blendSrc==GL_DST_COLOR)material.blendMode=SCNBlendModeMultiply;
        else material.blendMode=SCNBlendModeAlpha;
        SCNColorMask mask=0;
        if(colorMask[0])mask|=SCNColorMaskRed;
        if(colorMask[1])mask|=SCNColorMaskGreen;
        if(colorMask[2])mask|=SCNColorMaskBlue;
        if(colorMask[3])mask|=SCNColorMaskAlpha;
        material.colorBufferWriteMask=mask;
        // The game only calls glAlphaFunc(GL_GREATER, 0.1), which means cut-out textures such as
        // leaves, glass and plants. SceneKit's fragment modifier cannot see the sampled texel, so
        // testing _surface.diffuse.a there never discarded anything and every cut-out sprite drew the
        // black RGB that the atlases store in their transparent texels - the black outline around
        // leaves, plants and glass. The test is baked into the texture instead: clear pixels are
        // dropped, kept pixels are made fully opaque. That needs no shader at all, so the draw also
        // takes the fast path through SceneKit.
        // 2D sprites drawn with GL_BLEND stay exempt: the alpha test is a world-space cut-out rule
        // for leaves, plants and glass, and binarising the half transparent control pad, the
        // movement arrows and the jump button turned them into opaque grey tiles. In 2D with
        // blending on, the ordinary alpha blend already does what glAlphaFunc would have discarded.
        // With blending OFF the alpha test is the only thing that discards the transparent texels
        // (GUI text is drawn that way, e.g. the username screen before any screen has enabled
        // GL_BLEND): without the cut-out copy the whole glyph quad is written opaque and its
        // zero-alpha texels come out black, so the text does not read as text at all.
        bool cutout=caps[GL_ALPHA_TEST]&&alphaFunc==GL_GREATER&&hasTexture&&!darken&&!overlay
            &&!orthographic;
        if(cutout&&texture){
            SKTexture* masked=cutoutTexture(*texture,alphaRef);
            if(masked)material.diffuse.contents=masked;
            // The cut-out pass is drawn with blending off in GL, which SceneKit expresses as
            // SCNBlendModeReplace - and replace writes the texel's colour no matter what its alpha
            // is, so every dropped texel of a sprite came out as the black it stores in its
            // transparent area. Alpha blending is what makes alpha 0 write nothing, which is the
            // discard GL gets from glAlphaFunc; opaque texels are unaffected.
            material.blendMode=SCNBlendModeAlpha;
        }
        return material;
    }

    CPUVertex vertexAt(GLint index,const ResolvedAttribute& vertexAttribute,const ResolvedAttribute& texCoordAttribute,const ResolvedAttribute& colorAttribute,const ResolvedAttribute& normalAttribute){
        CPUVertex result;
        result.normal[0]=currentNormal.x;result.normal[1]=currentNormal.y;result.normal[2]=currentNormal.z;
        result.color[0]=currentColor.x;result.color[1]=currentColor.y;result.color[2]=currentColor.z;result.color[3]=currentColor.w;
        auto read=[&](const ResolvedAttribute& attribute,int components,float* output,bool normalized){
            int componentBytes=componentSize(attribute.type);
            const uint8_t* bytes=bytesForResolved(attribute,index,components*componentBytes);
            for(int componentIndex=0;componentIndex<components;componentIndex++)
                output[componentIndex]=component(bytes?bytes+componentIndex*componentBytes:nullptr,attribute.type,normalized);
        };
        read(vertexAttribute,3,result.position,false);
        if(texCoordAttribute.enabled)read(texCoordAttribute,2,result.uv,false);
        if(normalAttribute.enabled)read(normalAttribute,3,result.normal,false);
        if(colorAttribute.enabled){float values[4]={1,1,1,1};read(colorAttribute,colorAttribute.components,values,true);std::memcpy(result.color,values,sizeof(values));}
        return result;
    }
    // The GPU vertex path. SceneKit on watchOS is Metal backed, so instead of transforming and
    // clipping every vertex on the CPU, the GL matrices are handed to SceneKit: the node's
    // transform becomes "GL model-view, rescaled into the host camera's frustum", and SceneKit's
    // own vertex stage does the perspective divide, the near-plane clipping and the rasterising.
    //
    // The rescale is what makes this exact. The host camera projects a world point p to
    //   ndc.x = p.x / (tanHalf * aspect * -p.z), ndc.y = p.y / (tanHalf * -p.z)
    // while GL projects a view point v to ndc = clip.xy / clip.w with clip = projection * v. For a
    // perspective projection clip.w equals -v.z, so choosing
    //   p.x = clip.x * tanHalf * aspect, p.y = clip.y * tanHalf, p.z = v.z
    // makes the two agree. The map is linear in v, which is what lets the GPU keep clipping in
    // clip space: a vertex behind the eye is rejected by the near plane instead of being faked.
    Mat4 cameraRescale(const Mat4& projection,bool orthographic,float tanHalfFov,float aspect,float minimumDistance){
        Mat4 result;
        // The 2D layers sit on a plane two units in front of the camera instead of hugging the near
        // plane. A z scale of 1e-6 made the node transform nearly singular, and SceneKit answers a
        // transform it cannot invert by dropping the node, so the hearts and hotbar never showed.
        const float planeDistance=orthographic?std::max(minimumDistance,2.0f):1.0f;
        const float scaleX=tanHalfFov*aspect*planeDistance;
        const float scaleY=tanHalfFov*planeDistance;
        result.m[0]=projection.m[0]*scaleX;result.m[4]=projection.m[4]*scaleX;
        result.m[8]=projection.m[8]*scaleX;result.m[12]=projection.m[12]*scaleX;
        result.m[1]=projection.m[1]*scaleY;result.m[5]=projection.m[5]*scaleY;
        result.m[9]=projection.m[9]*scaleY;result.m[13]=projection.m[13]*scaleY;
        if(orthographic){
            // A 2D layer has no meaningful depth, so it is flattened onto one plane in front of the
            // camera and drawn in submission order. The z scale is 1 (invertible) and the caller
            // cancels the model-view z translation afterwards, which pins every 2D vertex to that
            // plane. A tiny scale here made the transform nearly singular and SceneKit dropped the
            // node, so the hearts and hotbar were never drawn.
            result.m[2]=0;result.m[6]=0;result.m[10]=1;result.m[14]=0;
        }else{
            // The real view depth is kept, so SceneKit's depth buffer and fog see what GL saw.
            result.m[2]=0;result.m[6]=0;result.m[10]=1;result.m[14]=0;
        }
        result.m[3]=0;result.m[7]=0;result.m[11]=0;result.m[15]=1;
        return result;
    }

    // OpenGL ES 1 fixed-function lighting, evaluated per vertex on the GPU. This is the Metal
    // Shading Language equivalent of litColor(): the model-view matrix and both lights arrive as
    // custom uniforms, and the result replaces the vertex colour.
    //
    // Fog rides along in the same modifier. SCNScene's own fog is scene wide, so putting it there
    // meant the last draw of the frame decided the fog of every node: the cloud layer, drawn with a
    // much further fog range than the terrain, came out tinted by the terrain fog instead of staying
    // white, and the sky lost its gradient. Here each draw evaluates its own fog, per vertex, with
    // the camera of this frame - so it stays correct while the player walks, which a baked vertex
    // colour could not (the chunk geometry is cached across frames).
    //
    // The depth the fog reads is -_geometry.position.z, NOT (mcpModelView * position).z: the packed
    // positions are already in camera space (projectToCamera puts the real view depth in z), so
    // applying the model-view again would measure the distance to a point in world space - a few
    // hundred blocks for anything on screen - which saturates the fog to 1.0 and paints a uniform
    // veil over the whole frame.
    static NSString* lightingModifier(){
        return @"#pragma arguments\n"
            "float4x4 mcpModelView;\n"
            "float4 mcpAmbient;\n"
            "float4 mcpLightPosition0;\n"
            "float4 mcpLightAmbient0;\n"
            "float4 mcpLightDiffuse0;\n"
            "float4 mcpLightPosition1;\n"
            "float4 mcpLightAmbient1;\n"
            "float4 mcpLightDiffuse1;\n"
            "float mcpLighting;\n"
            "float4 mcpFogColor;\n"
            "float mcpFogStart;\n"
            "float mcpFogEnd;\n"
            "float mcpFogDensity;\n"
            "float mcpFogMode;\n"
            "#pragma body\n"
            "{\n"
            "    float4 base = _geometry.color;\n"
            "    if (mcpLighting > 0.5) {\n"
            "        float4 view = mcpModelView * float4(_geometry.position.xyz, 1.0);\n"
            "        float3 rawNormal = (mcpModelView * float4(_geometry.normal, 0.0)).xyz;\n"
            "        float normalLength = length(rawNormal);\n"
            "        float3 n = normalLength > 0.000001 ? rawNormal / normalLength : float3(0.0, 0.0, 1.0);\n"
            "        float4 light = mcpAmbient;\n"
            "        float4 d0 = mcpLightPosition0;\n"
            "        if (d0.w != 0.0) d0 = float4(d0.xyz - view.xyz, 0.0);\n"
            "        float length0 = length(d0.xyz);\n"
            "        if (length0 > 0.000001) light += mcpLightAmbient0 + mcpLightDiffuse0 * max(0.0, dot(n, d0.xyz / length0));\n"
            "        float4 d1 = mcpLightPosition1;\n"
            "        if (d1.w != 0.0) d1 = float4(d1.xyz - view.xyz, 0.0);\n"
            "        float length1 = length(d1.xyz);\n"
            "        if (length1 > 0.000001) light += mcpLightAmbient1 + mcpLightDiffuse1 * max(0.0, dot(n, d1.xyz / length1));\n"
            "        base = float4(clamp(base.rgb * light.rgb, 0.0, 1.0), clamp(base.a, 0.0, 1.0));\n"
            "    }\n"
            "    if (mcpFogMode > 0.5) {\n"
            "        float depth = max(0.0, -_geometry.position.z);\n"
            "        float factor;\n"
            "        if (mcpFogMode < 1.5) {\n"
            "            factor = clamp((depth - mcpFogStart) / max(0.001, mcpFogEnd - mcpFogStart), 0.0, 1.0);\n"
            "        } else {\n"
            "            float distance = mcpFogMode < 2.5 ? depth : depth * depth;\n"
            "            factor = clamp(1.0 - exp(-mcpFogDensity * distance), 0.0, 1.0);\n"
            "        }\n"
            "        base.rgb = mix(base.rgb, mcpFogColor.rgb, factor);\n"
            "    }\n"
            "    _geometry.color = base;\n"
            "}\n";
    }

    // Binds the uniforms the geometry modifier reads. It runs on every draw, including cache hits:
    // one cached SCNGeometry can be reused by several nodes with different transforms.
    // The light state is hashed without the model-view: the matrix follows the camera and therefore
    // changes every frame, while the ambient and both lights change a handful of times a session.
    uint64_t lightingStateSignature()const{
        auto iterator=caps.find(GL_LIGHTING);
        if(iterator==caps.end()||!iterator->second)return 0ull;
        uint64_t hash=1469598103934665603ull;
        auto mix=[&](const void* bytes,size_t size){
            const uint8_t* values=(const uint8_t*)bytes;
            for(size_t index=0;index<size;index++)hash=(hash^values[index])*1099511628211ull;
        };
        mix(&globalAmbient,sizeof(globalAmbient));
        auto lightAt=[&](int index){
            auto cap=index==0?caps.find(GL_LIGHT0):caps.find(GL_LIGHT1);
            const bool enabled=cap!=caps.end()&&cap->second;
            if(!enabled){Vec4 zero{0,0,0,0};mix(&zero,sizeof(zero));return;}
            mix(&lights[index].position,sizeof(Vec4));
            mix(&lights[index].ambient,sizeof(Vec4));
            mix(&lights[index].diffuse,sizeof(Vec4));
        };
        lightAt(0);lightAt(1);
        return hash;
    }
    void bindLightingUniforms(SCNGeometry* geometry,const Mat4& modelView){
        const bool lightingEnabled=caps[GL_LIGHTING];
        [geometry setValue:@(lightingEnabled?1.0f:0.0f) forKey:@"mcpLighting"];
        // All uniforms are bound on every draw: SceneKit expects the declared arguments to exist,
        // and the cost is a dozen small values next to a frame worth of geometry.
        // A float4x4 uniform is bound from an NSValue. CATransform3D is what Apple's table names,
        // but it is unavailable on watchOS; SCNMatrix4 has the same column-major layout.
        SCNMatrix4 modelViewMatrix;
        std::memcpy(&modelViewMatrix,modelView.m,sizeof(modelViewMatrix));
        [geometry setValue:[NSValue valueWithSCNMatrix4:modelViewMatrix] forKey:@"mcpModelView"];
        [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(globalAmbient.x,globalAmbient.y,globalAmbient.z,globalAmbient.w)] forKey:@"mcpAmbient"];
        const bool light0Enabled=caps[GL_LIGHT0],light1Enabled=caps[GL_LIGHT1];
        for(int index=0;index<2;index++){
            // A disabled light contributes nothing, which is the same as all-zero ambient and diffuse.
            const bool enabled=index==0?light0Enabled:light1Enabled;
            const LightState& light=lights[index];
            Vec4 position=enabled?light.position:Vec4{0,0,0,0};
            Vec4 ambient=enabled?light.ambient:Vec4{0,0,0,0};
            Vec4 diffuse=enabled?light.diffuse:Vec4{0,0,0,0};
            NSString* suffix=index==0?@"0":@"1";
            [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(position.x,position.y,position.z,position.w)] forKey:[@"mcpLightPosition" stringByAppendingString:suffix]];
            [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(ambient.x,ambient.y,ambient.z,ambient.w)] forKey:[@"mcpLightAmbient" stringByAppendingString:suffix]];
            [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(diffuse.x,diffuse.y,diffuse.z,diffuse.w)] forKey:[@"mcpLightDiffuse" stringByAppendingString:suffix]];
        }
    }
    static bool sameVec(const Vec4& a,const Vec4& b){return a.x==b.x&&a.y==b.y&&a.z==b.z&&a.w==b.w;}
    // Per-field sync of the lighting uniforms against the values the cached geometry already
    // carries. Every key-value-coded set makes SceneKit rebuild shading state, so on an ordinary
    // frame where only the camera moved this writes one matrix (or, for a rotating camera, two
    // light positions) instead of all fourteen values. The first frame of a geometry goes through
    // bindLightingUniforms, which declares every argument SceneKit expects.
    void syncLightingUniforms(SCNGeometry* geometry,const Mat4& modelView,CachedGeometry* cached){
        const bool lightingEnabled=caps[GL_LIGHTING];
        const float lightingFlag=lightingEnabled?1.0f:0.0f;
        const bool light0Enabled=caps[GL_LIGHT0],light1Enabled=caps[GL_LIGHT1];
        if(!cached->lightsBound){
            bindLightingUniforms(geometry,modelView);
            cached->lightsBound=true;
            cached->boundLightingFlag=lightingFlag;
            cached->boundAmbient=globalAmbient;
            for(int index=0;index<2;index++){
                const bool enabled=index==0?light0Enabled:light1Enabled;
                const LightState& light=lights[index];
                cached->boundLightPos[index]=enabled?light.position:Vec4{0,0,0,0};
                cached->boundLightAmbient[index]=enabled?light.ambient:Vec4{0,0,0,0};
                cached->boundLightDiffuse[index]=enabled?light.diffuse:Vec4{0,0,0,0};
            }
            std::memcpy(cached->lightMatrix,modelView.m,sizeof(modelView.m));
            cached->lightSignature=lightingStateSignature();
            return;
        }
        if(cached->boundLightingFlag!=lightingFlag){
            [geometry setValue:@(lightingFlag) forKey:@"mcpLighting"];
            cached->boundLightingFlag=lightingFlag;
        }
        if(!sameVec(cached->boundAmbient,globalAmbient)){
            [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(globalAmbient.x,globalAmbient.y,globalAmbient.z,globalAmbient.w)] forKey:@"mcpAmbient"];
            cached->boundAmbient=globalAmbient;
        }
        for(int index=0;index<2;index++){
            const bool enabled=index==0?light0Enabled:light1Enabled;
            const LightState& light=lights[index];
            Vec4 position=enabled?light.position:Vec4{0,0,0,0};
            Vec4 ambient=enabled?light.ambient:Vec4{0,0,0,0};
            Vec4 diffuse=enabled?light.diffuse:Vec4{0,0,0,0};
            NSString* suffix=index==0?@"0":@"1";
            if(!sameVec(cached->boundLightPos[index],position)){
                [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(position.x,position.y,position.z,position.w)] forKey:[@"mcpLightPosition" stringByAppendingString:suffix]];
                cached->boundLightPos[index]=position;
            }
            if(!sameVec(cached->boundLightAmbient[index],ambient)){
                [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(ambient.x,ambient.y,ambient.z,ambient.w)] forKey:[@"mcpLightAmbient" stringByAppendingString:suffix]];
                cached->boundLightAmbient[index]=ambient;
            }
            if(!sameVec(cached->boundLightDiffuse[index],diffuse)){
                [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(diffuse.x,diffuse.y,diffuse.z,diffuse.w)] forKey:[@"mcpLightDiffuse" stringByAppendingString:suffix]];
                cached->boundLightDiffuse[index]=diffuse;
            }
        }
        // The model-view is only read by the shader while lighting is on. Skipping it for unlit
        // fog-only draws keeps the camera motion from touching every chunk geometry every frame.
        if(lightingEnabled&&std::memcmp(cached->lightMatrix,modelView.m,sizeof(modelView.m))!=0){
            SCNMatrix4 matrix;
            std::memcpy(&matrix,modelView.m,sizeof(matrix));
            [geometry setValue:[NSValue valueWithSCNMatrix4:matrix] forKey:@"mcpModelView"];
            std::memcpy(cached->lightMatrix,modelView.m,sizeof(modelView.m));
        }
        cached->lightSignature=lightingStateSignature();
    }
    // Per-field sync of the fog uniforms; fog colour drifts every time the sky does, so re-writing
    // all five values for every fogged geometry made the atlas refresh look cheap.
    void syncFogUniforms(SCNGeometry* geometry,CachedGeometry* cached,uint64_t fog){
        if(cached->fogSignature==fog)return;
        if(fog==~0ull){
            if(cached->boundFogMode!=0.0f){
                [geometry setValue:@(0.0f) forKey:@"mcpFogMode"];
                cached->boundFogMode=0.0f;
            }
            cached->fogSignature=fog;
            return;
        }
        const float mode=fogMode==GL_LINEAR?1.0f:(fogMode==GL_EXP2?3.0f:2.0f);
        if(cached->boundFogMode!=mode){[geometry setValue:@(mode) forKey:@"mcpFogMode"];cached->boundFogMode=mode;}
        if(cached->boundFogStart!=fogStart){[geometry setValue:@(fogStart) forKey:@"mcpFogStart"];cached->boundFogStart=fogStart;}
        if(cached->boundFogEnd!=fogEnd){[geometry setValue:@(fogEnd) forKey:@"mcpFogEnd"];cached->boundFogEnd=fogEnd;}
        if(cached->boundFogDensity!=fogDensity){[geometry setValue:@(fogDensity) forKey:@"mcpFogDensity"];cached->boundFogDensity=fogDensity;}
        Vec4 color{fogColor.x,fogColor.y,fogColor.z,1};
        if(!sameVec(cached->boundFogColor,color)){
            [geometry setValue:[NSValue valueWithSCNVector4:SCNVector4Make(fogColor.x,fogColor.y,fogColor.z,1)] forKey:@"mcpFogColor"];
            cached->boundFogColor=color;
        }
        cached->fogSignature=fog;
    }
    // Conservative bounding-box test against the camera frustum in camera space (camera at the
    // origin, looking down -z). Five planes are tested: near, left, right, bottom and top. The
    // frustum is widened by 2% and the near plane pulled in, so a box that is merely close to the
    // edge is never rejected - only one that lies completely outside a single plane is culled.
    static bool boxOutsideFrustum(const Mat4& transform,const float* boxMin,const float* boxMax,float tanHalfFov,float aspect,float nearPlane){
        const float limitX=tanHalfFov*aspect*1.02f,limitY=tanHalfFov*1.02f;
        const float planes[5][4]={
            {-1,0,-limitX,0},
            {1,0,-limitX,0},
            {0,-1,-limitY,0},
            {0,1,-limitY,0},
            {0,0,-1,-nearPlane*0.5f}
        };
        for(int plane=0;plane<5;plane++){
            const float a=planes[plane][0],b=planes[plane][1],c=planes[plane][2],d=planes[plane][3];
            float best=-1e30f;
            for(int corner=0;corner<8;corner++){
                Vec4 p=transform*Vec4{(corner&1)?boxMax[0]:boxMin[0],(corner&2)?boxMax[1]:boxMin[1],(corner&4)?boxMax[2]:boxMin[2],1};
                const float value=a*p.x+b*p.y+c*p.z+d;
                if(value>best)best=value;
            }
            if(best<0.0f)return true;
        }
        return false;
    }

    void drawGpu(GLenum mode,GLint first,GLsizei count,const Mat4& modelView,const Mat4& projection,const Mat4& textureMatrix,bool orthographic,bool darken,float tanHalfFov,float aspect,float minimumDistance){
        const double tEnter=NSDate.timeIntervalSinceReferenceDate;
        const ResolvedAttribute vertexAttribute=resolveAttribute(vertex,3);
        const ResolvedAttribute texCoordAttribute=resolveAttribute(texCoord,2);
        const ResolvedAttribute normalAttribute=resolveAttribute(normal,3);
        const ResolvedAttribute colorAttribute=resolveAttribute(color,std::min(4,color.size));
        auto textureIterator=textures.find(boundTexture);
        if(textureIterator!=textures.end())ensureTexture(textureIterator->second);
        bool hasTexture=caps[GL_TEXTURE_2D]&&textureIterator!=textures.end()&&textureIterator->second.texture!=nil;
        const bool overlay=caps[GL_BLEND]&&blendSrc==GL_DST_COLOR&&blendDst==GL_SRC_COLOR;
        const bool cutout=caps[GL_ALPHA_TEST]&&alphaFunc==GL_GREATER&&hasTexture&&!darken&&!overlay&&!orthographic;
        // Resolved once per draw: a per-vertex map lookup would cost a hash per vertex.
        const bool fogOn=!orthographic&&!darken&&fogEnabled();

        // 2D draws whose texture coordinates run past [0,1] with GL_REPEAT (the tiled dirt
        // background of the menu screens) cannot rely on SceneKit's sampler wrap: on watchOS it
        // clamps to the border texel and smears it over the rest of the quad. Their tiling is done
        // on the mesh below (each triangle is clipped into the UV unit cells it covers and its
        // UVs become the fractional part) and the sampler clamps. The tiling used to be baked into
        // a second, pre-tiled SKTexture; a derived texture never rendered in the pure-2D frames on
        // the watch (single flat tile), so only the texture built straight from the upload is used.
        bool tiledUvs=false;
        if(orthographic&&hasTexture&&textureIterator!=textures.end()
            &&(textureIterator->second.wrapS==GL_REPEAT||textureIterator->second.wrapT==GL_REPEAT)){
            const TextureState& candidate=textureIterator->second;
            float umin=1e30f,umax=-1e30f,vmin=1e30f,vmax=-1e30f;
            for(int index=0;index<count;index++){
                CPUVertex sample=vertexAt(first+index,vertexAttribute,texCoordAttribute,colorAttribute,normalAttribute);
                Vec4 uv=textureMatrix*Vec4{sample.uv[0],sample.uv[1],0,1};
                umin=std::min(umin,uv.x);umax=std::max(umax,uv.x);
                vmin=std::min(vmin,uv.y);vmax=std::max(vmax,uv.y);
            }
            const float high=std::max(std::max(std::fabs(umin),std::fabs(umax)),std::max(std::fabs(vmin),std::fabs(vmax)));
            if(high>1.0005f&&umin>=-0.0005f&&vmin>=-0.0005f&&candidate.width>0&&candidate.height>0)tiledUvs=true;
        }

        // Everything that changes the packed vertex data or the material identifies this draw. A
        // terrain chunk keeps the same VBO for many frames, so its packed SCNGeometry is built once
        // instead of re-reading and re-packing every vertex on every frame.
        DrawKey key{};
        key.mode=mode;key.first=first;key.count=count;
        // A buffer's content stamp identifies the bytes a draw reads. It used to hash the bytes this
        // draw reads on every frame - four attribute passes over the whole vertex data, ~17 MB per
        // frame and about 35 ms of the frame time. The same work is now done once per upload instead.
        bool bufferBacked=vertex.buffer!=0
            &&(!texCoord.enabled||texCoord.buffer!=0)
            &&(!color.enabled||color.buffer!=0)
            &&(!caps[GL_LIGHTING]||!normal.enabled||normal.buffer!=0);
        auto stampAttribute=[&](const PointerState& state,GLuint* bufferSlot)->uint64_t{
            auto iterator=buffers.find(state.buffer);
            if(iterator==buffers.end())return 0ull;
            uint64_t stamp=bufferStamp(iterator->second);
            // Tesselator rotates through a pool of 128 stream buffers, so the same 2D sprite
            // arrives with a different buffer id every frame and a key on the buffer id never
            // hits. 2D geometry is identified by the uploaded content stamp instead - the packed
            // vertices only depend on the bytes, the remaining attributes are still in the key.
            if(orthographic&&iterator->second.bytes.size()<=((size_t)1<<19)){
                *bufferSlot=0;
                return iterator->second.contentHash;
            }
            return stamp;
        };
        auto identify=[&](int slot,const PointerState& state,GLint components){
            key.attributes[slot].buffer=state.buffer;
            key.attributes[slot].pointer=state.pointer;
            key.attributes[slot].stride=state.stride;
            key.attributes[slot].type=state.type;
            key.attributes[slot].size=components;
            if(bufferBacked){key.attributes[slot].generation=stampAttribute(state,&key.attributes[slot].buffer);return;}
            // A client-side array has no upload to hang a stamp on, so the bytes this draw reads are
            // stamped here. It is the draw's own vertex data - a couple of kilobytes, not the whole
            // buffer - which is what makes the sky, the clouds and the HUD reuse their geometry on
            // the frames where they did not actually change instead of rebuilding eleven of them.
            uint64_t hash=1469598103934665603ull;
            if(state.pointer){
                const int componentBytes=componentSize(state.type);
                const size_t perVertex=(size_t)components*(size_t)componentBytes;
                const uint8_t* base=(const uint8_t*)state.pointer+(size_t)first*(size_t)state.stride;
                for(GLsizei index=0;index<count;index++){
                    const uint8_t* row=base+(size_t)index*(size_t)state.stride;
                    for(size_t byte=0;byte<perVertex;byte++)hash=(hash^(uint64_t)row[byte])*1099511628211ull;
                }
            }
            key.attributes[slot].generation=hash;
        };
        identify(0,vertex,3);identify(1,texCoord,2);identify(2,color,std::min(4,color.size));identify(3,normal,3);
        std::memcpy(key.color,&currentColor,sizeof(key.color));
        std::memcpy(key.textureMatrix,textureMatrix.m,sizeof(key.textureMatrix));
        key.tiledUvs=tiledUvs?1u:0u;
        if(orthographic)std::memcpy(key.modelView,modelView.m,sizeof(key.modelView));
        // The texture version is deliberately not part of the key: an animated atlas would
        // otherwise invalidate every chunk that shares it. A hit refreshes the material's contents
        // instead of repacking 100k vertices for a texture change.
        key.texture=boundTexture;
        const uint64_t currentTextureVersion=(hasTexture?textureIterator->second.version:0);
        if(!colorAttribute.enabled)std::memcpy(key.color,&currentColor,sizeof(key.color));
        key.layerBand=(layerCount>1?1u:0u);
        std::memcpy(&key.alphaReference,&alphaRef,sizeof(key.alphaReference));
        key.blendSource=blendSrc;key.blendDestination=blendDst;key.depthFunction=depthFunc;
        key.cullMode=cullFace;key.alphaFunction=alphaFunc;
        key.colorMaskBits=(colorMask[0]?1u:0u)|(colorMask[1]?2u:0u)|(colorMask[2]?4u:0u)|(colorMask[3]?8u:0u);
        if(orthographic)key.flags|=1u;
        if(darken)key.flags|=2u;
        if(caps[GL_BLEND])key.flags|=4u;
        if(cutout)key.flags|=8u;
        if(hasTexture)key.flags|=16u;
        if(caps[GL_CULL_FACE])key.flags|=32u;
        if(caps[GL_DEPTH_TEST])key.flags|=64u;
        if(depthMask)key.flags|=128u;
        // Lighting (and fog, which rides in the same modifier) decides whether the geometry carries
        // the custom vertex stage at all.
        if(caps[GL_LIGHTING])key.flags|=256u;
        if(overlay)key.flags|=512u;
        if(fogOn)key.flags|=1024u;
        if(hasTexture){
            if(textureIterator->second.minFilter==GL_LINEAR)key.textureFlags|=1u;
            if(textureIterator->second.magFilter==GL_LINEAR)key.textureFlags|=2u;
            if(textureIterator->second.wrapS==GL_CLAMP_TO_EDGE)key.textureFlags|=4u;
            if(textureIterator->second.wrapT==GL_CLAMP_TO_EDGE)key.textureFlags|=8u;
        }

        // 2D layers are packed straight into camera space, exactly like the software path, and use
        // an identity node transform. Their GL coordinates are in a scaled GUI space (for example
        // 62x74 for a 187x223 screen), and projecting them here avoids depending on how SceneKit
        // interprets a non-uniform node matrix.
        Mat4 nodeTransform;
        if(!orthographic)nodeTransform=cameraRescale(projection,false,tanHalfFov,aspect,minimumDistance)*modelView;
        SCNMatrix4 transform;
        std::memcpy(&transform,nodeTransform.m,sizeof(transform));
        // Cost split of the per-draw path: attributes and key, the geometry miss itself, the uniform
        // writes and the node writes. Together they must add up to drawSeconds.
        const double tKey=NSDate.timeIntervalSinceReferenceDate;
        preSeconds+=tKey-tEnter;
        const double packBefore=packSeconds,scnBefore=scnSeconds,materialBefore=materialSeconds,nodeBefore=nodeSeconds;

        // Stream buffers may be re-uploaded every frame; the content stamp above tells whether the
        // data changed, so only the buffer's existence matters here. Client-side arrays are stamped
        // from the draw's own bytes, which makes them cacheable on the frames where they repeat.
        bool cacheable=bufferBacked;
        if(bufferBacked){
            auto iterator=buffers.find(vertex.buffer);
            if(iterator==buffers.end()||iterator->second.bytes.empty()){cacheable=false;cacheNoBytes++;}
        }else{
            cacheable=vertex.pointer!=nullptr;
            if(!cacheable)cacheNoBuffer++;
        }
        SCNGeometry* geometry=nil;
        SCNMaterial* material=nil;
        NSInteger vertexCount=0;
        bool fogAttached=false;
        if(cacheable){
            auto iterator=geometryCache.find(key);
            if(iterator!=geometryCache.end()&&iterator->second.geometry){
                // A geometry cached without the fog modifier can only be reused while its fog factor
                // stays zero; if the game made fog visible inside its box, rebuild it with the modifier.
                bool fogNowShows=false;
                if(!iterator->second.fogAttached&&!caps[GL_LIGHTING]&&caps[GL_FOG]&&!orthographic&&!darken&&iterator->second.boundsValid){
                    fogNowShows=fogFactor(std::max(0.0f,-iterator->second.boundsMin[2]))>0.0f;
                }
                if(!fogNowShows){
                geometry=iterator->second.geometry;
                material=iterator->second.material;
                vertexCount=iterator->second.vertexCount;
                fogAttached=iterator->second.fogAttached;
                if(iterator->second.textureVersion!=currentTextureVersion&&material){
                    // An animated atlas changes every frame; its geometry is reused and only the
                    // texture on the material is swapped.
                    if(iterator->second.overlay){
                        // A multiply overlay has its own baked copy of the atlas; rebuild that.
                        SKTexture* reused=hasTexture?overlayTexture(textureIterator->second,2.0f*clampf(currentColor.x,0,1),caps[GL_ALPHA_TEST],alphaRef):nil;
                        material.diffuse.contents=reused?reused:[SKColor whiteColor];
                    }else{
                        material.diffuse.contents=(hasTexture?(cutout?cutoutTexture(textureIterator->second,alphaRef):textureIterator->second.texture):[SKColor whiteColor]);
                    }
                    iterator->second.textureVersion=currentTextureVersion;
                }
                iterator->second.lastFrame=frameStamp;
                cacheHits++;
                }
            }
        }
        // Bounding box of the geometry built on a cache miss, for the frustum cull below.
        float missMin[3]={0,0,0},missMax[3]={0,0,0};
        bool missBoundsValid=false;
        if(!geometry){
            cacheMisses++;
            const NSTimeInterval packStarted=NSDate.timeIntervalSinceReferenceDate;
            // Nothing is transformed here: the vertices go to the GPU exactly as GL handed them over.
            std::vector<float> positions,normals,colors,uvs;
            positions.reserve((size_t)count*3);normals.reserve((size_t)count*3);
            colors.reserve((size_t)count*4);uvs.reserve((size_t)count*2);
            std::vector<uint32_t> indices;
            indices.reserve((size_t)count*3);
            SCNGeometryPrimitiveType primitive=SCNGeometryPrimitiveTypeTriangles;
            bool anyVertex=false;
            // Normals only reach the GPU for lit draws (entities) - everything else is unlit and
            // carries its shading in the vertex colour. Attaching a normal source to every chunk
            // and quad pushed 12 unused bytes per vertex through SceneKit's vertex stage: at
            // ~110k vertices a frame that is a third of the vertex data on a watch GPU.
            const bool needNormals=caps[GL_LIGHTING]||(caps[GL_FOG]&&!orthographic&&darken);
            auto emitVertex=[&](const CPUVertex& value,float u,float v){
                float px=value.position[0],py=value.position[1],pz=value.position[2];
                if(orthographic){
                    // Same mapping as projectToCamera: the full GL model-view then the projection
                    // turn GUI pixels into camera space on a shallow plane. The model-view must
                    // not be skipped here: the GUI translates and scales 2D elements with it (the
                    // touch feedback circle follows the finger through glTranslatef, scaled text
                    // through glScalef), and dropping it pinned the circle to the top-left corner.
                    Vec4 view=modelView*Vec4{value.position[0],value.position[1],value.position[2],1};
                    Vec4 clip=projection*view;
                    float depth=clampf(clip.z*0.5f+0.5f,0,1);
                    float distance=minimumDistance+depth*0.8f;
                    px=clip.x*distance*tanHalfFov*aspect;py=clip.y*distance*tanHalfFov;pz=-distance;
                }
                if(!anyVertex){
                    missMin[0]=missMax[0]=px;missMin[1]=missMax[1]=py;missMin[2]=missMax[2]=pz;missBoundsValid=true;
                    anyVertex=true;
                }else{
                    missMin[0]=std::min(missMin[0],px);missMax[0]=std::max(missMax[0],px);
                    missMin[1]=std::min(missMin[1],py);missMax[1]=std::max(missMax[1],py);
                    missMin[2]=std::min(missMin[2],pz);missMax[2]=std::max(missMax[2],pz);
                }
                positions.insert(positions.end(),{px,py,pz});
                if(needNormals)normals.insert(normals.end(),{value.normal[0],value.normal[1],value.normal[2]});
                // glColor is the fallback when no colour array is bound, matching the software rasterizer.
                Vec4 base=colorAttribute.enabled
                    ?Vec4{value.color[0],value.color[1],value.color[2],value.color[3]}
                    :currentColor;
                // The vignette and the "2 * source * destination" overlay fold the colour into their
                // texture, so it must not apply twice.
                if(darken||overlay)base={1,1,1,1};
                colors.insert(colors.end(),{base.x,base.y,base.z,base.w});
                uvs.insert(uvs.end(),{u,v});
            };
            if(tiledUvs){
                // Tiled 2D draw: read the vertices once, then clip every triangle against the UV
                // unit cells it covers. Each piece keeps its screen position but its UVs are the
                // fractional part inside the cell, so a clamping sampler shows the whole texture in
                // every cell - GL_REPEAT on the CPU, independent of SceneKit's wrap support.
                std::vector<CPUVertex> gathered((size_t)count);
                for(int index=0;index<count;index++){
                    CPUVertex value=vertexAt(first+index,vertexAttribute,texCoordAttribute,colorAttribute,normalAttribute);
                    // The texture matrix has no SceneKit equivalent for a custom vertex stage, so it stays here.
                    Vec4 uv=textureMatrix*Vec4{value.uv[0],value.uv[1],0,1};
                    value.uv[0]=uv.x;value.uv[1]=uv.y;
                    gathered[(size_t)index]=value;
                }
                auto clipToLine=[&](std::vector<CPUVertex>& polygon,int axis,float limit,bool keepGreater){
                    std::vector<CPUVertex> kept;
                    const size_t size=polygon.size();
                    kept.reserve(size+2);
                    for(size_t index=0;index<size;index++){
                        const CPUVertex& a=polygon[index];const CPUVertex& b=polygon[(index+1)%size];
                        const float da=(axis==0?a.uv[0]:a.uv[1])-limit;
                        const float db=(axis==0?b.uv[0]:b.uv[1])-limit;
                        const bool insideA=keepGreater?da>=0:da<=0;
                        const bool insideB=keepGreater?db>=0:db<=0;
                        if(insideA)kept.push_back(a);
                        if(insideA!=insideB){
                            const float t=da/(da-db);
                            CPUVertex middle;
                            for(int c=0;c<3;c++){
                                middle.position[c]=a.position[c]+t*(b.position[c]-a.position[c]);
                                middle.normal[c]=a.normal[c]+t*(b.normal[c]-a.normal[c]);
                            }
                            for(int c=0;c<4;c++)middle.color[c]=a.color[c]+t*(b.color[c]-a.color[c]);
                            for(int c=0;c<2;c++)middle.uv[c]=a.uv[c]+t*(b.uv[c]-a.uv[c]);
                            kept.push_back(middle);
                        }
                    }
                    polygon.swap(kept);
                };
                auto emitTriangle=[&](const CPUVertex& a,const CPUVertex& b,const CPUVertex& c){
                    const float u0=std::min(a.uv[0],std::min(b.uv[0],c.uv[0]));
                    const float u1=std::max(a.uv[0],std::max(b.uv[0],c.uv[0]));
                    const float v0=std::min(a.uv[1],std::min(b.uv[1],c.uv[1]));
                    const float v1=std::max(a.uv[1],std::max(b.uv[1],c.uv[1]));
                    const int firstU=(int)std::floor(u0+0.0001f),lastU=(int)std::floor(u1-0.0001f);
                    const int firstV=(int)std::floor(v0+0.0001f),lastV=(int)std::floor(v1-0.0001f);
                    // A runaway UV range would explode the vertex count; the game's background is
                    // about 7 x 8 tiles, so sixteen cells per axis is plenty.
                    for(int cellU=firstU;cellU<=lastU&&cellU<firstU+16;cellU++){
                        for(int cellV=firstV;cellV<=lastV&&cellV<firstV+16;cellV++){
                            std::vector<CPUVertex> polygon{a,b,c};
                            clipToLine(polygon,0,(float)cellU,true);if(polygon.size()<3)continue;
                            clipToLine(polygon,0,(float)(cellU+1),false);if(polygon.size()<3)continue;
                            clipToLine(polygon,1,(float)cellV,true);if(polygon.size()<3)continue;
                            clipToLine(polygon,1,(float)(cellV+1),false);if(polygon.size()<3)continue;
                            const uint32_t base=(uint32_t)(positions.size()/3);
                            for(size_t index=0;index<polygon.size();index++){
                                const CPUVertex& value=polygon[index];
                                emitVertex(value,value.uv[0]-(float)cellU,value.uv[1]-(float)cellV);
                            }
                            for(size_t index=1;index+1<polygon.size();index++)indices.insert(indices.end(),{base,base+(uint32_t)index,base+(uint32_t)(index+1)});
                        }
                    }
                };
                if(mode==GL_TRIANGLES){
                    for(int index=0;index+2<count;index+=3)emitTriangle(gathered[index],gathered[index+1],gathered[index+2]);
                }else if(mode==GL_TRIANGLE_STRIP){
                    for(int index=0;index+2<count;index++){
                        if(index&1)emitTriangle(gathered[index+1],gathered[index],gathered[index+2]);
                        else emitTriangle(gathered[index],gathered[index+1],gathered[index+2]);
                    }
                }else if(mode==GL_TRIANGLE_FAN){
                    for(int index=1;index+1<count;index++)emitTriangle(gathered[0],gathered[index],gathered[index+1]);
                }else if(mode==GL_QUADS){
                    for(int index=0;index+3<count;index+=4){
                        emitTriangle(gathered[index],gathered[index+1],gathered[index+2]);
                        emitTriangle(gathered[index],gathered[index+2],gathered[index+3]);
                    }
                }else return;
            }else{
                for(int index=0;index<count;index++){
                    CPUVertex value=vertexAt(first+index,vertexAttribute,texCoordAttribute,colorAttribute,normalAttribute);
                    // The texture matrix has no SceneKit equivalent for a custom vertex stage, so it stays here.
                    Vec4 uv=textureMatrix*Vec4{value.uv[0],value.uv[1],0,1};
                    emitVertex(value,uv.x,uv.y);
                }
                // No clipping on the CPU: the GPU clips against the near plane in clip space.
                if(mode==GL_TRIANGLES){
                    for(int index=0;index+2<count;index+=3)indices.insert(indices.end(),{(uint32_t)index,(uint32_t)index+1,(uint32_t)index+2});
                }else if(mode==GL_TRIANGLE_STRIP){
                    for(int index=0;index+2<count;index++){
                        if(index&1)indices.insert(indices.end(),{(uint32_t)index+1,(uint32_t)index,(uint32_t)index+2});
                        else indices.insert(indices.end(),{(uint32_t)index,(uint32_t)index+1,(uint32_t)index+2});
                    }
                }else if(mode==GL_TRIANGLE_FAN){
                    for(int index=1;index+1<count;index++)indices.insert(indices.end(),{0u,(uint32_t)index,(uint32_t)index+1});
                }else if(mode==GL_QUADS){
                    for(int index=0;index+3<count;index+=4){
                        uint32_t base=(uint32_t)index;
                        indices.insert(indices.end(),{base,base+1,base+2,base,base+2,base+3});
                    }
                }else if(mode==GL_LINES){
                    primitive=SCNGeometryPrimitiveTypeLine;
                    for(int index=0;index+1<count;index+=2)indices.insert(indices.end(),{(uint32_t)index,(uint32_t)index+1});
                }else if(mode==GL_LINE_STRIP){
                    primitive=SCNGeometryPrimitiveTypeLine;
                    for(int index=0;index+1<count;index++)indices.insert(indices.end(),{(uint32_t)index,(uint32_t)index+1});
                }else if(mode==GL_LINE_LOOP){
                    primitive=SCNGeometryPrimitiveTypeLine;
                    for(int index=0;index<count;index++)indices.insert(indices.end(),{(uint32_t)index,(uint32_t)((index+1)%count)});
                }else if(mode==GL_POINTS){
                    primitive=SCNGeometryPrimitiveTypePoint;
                    for(int index=0;index<count;index++)indices.push_back((uint32_t)index);
                }else return;
            }
            if(indices.empty())return;

            vertexCount=(NSInteger)(positions.size()/3);
            if(stageDiagnostics&&!dumpTriggered&&vertexCount>500){dumpTriggered=true;dumpFrames=3;}
            NSData* positionData=[NSData dataWithBytes:positions.data() length:positions.size()*sizeof(float)];
            // Split the cost: the vertex read/pack loop above versus the SceneKit object churn below.
            const NSTimeInterval sceneStarted=NSDate.timeIntervalSinceReferenceDate;
            packSeconds+=sceneStarted-packStarted;
            packedVertices+=(uint64_t)vertexCount;
            NSData* colorData=[NSData dataWithBytes:colors.data() length:colors.size()*sizeof(float)];
            NSData* uvData=[NSData dataWithBytes:uvs.data() length:uvs.size()*sizeof(float)];
            SCNGeometrySource* positionSource=geometrySource(positionData,SCNGeometrySourceSemanticVertex,vertexCount,3);
            SCNGeometrySource* colorSource=geometrySource(colorData,SCNGeometrySourceSemanticColor,vertexCount,4);
            SCNGeometrySource* uvSource=geometrySource(uvData,SCNGeometrySourceSemanticTexcoord,vertexCount,2);
            NSMutableArray<SCNGeometrySource*>* sources=[NSMutableArray arrayWithObjects:positionSource,colorSource,uvSource,nil];
            if(needNormals){
                NSData* normalData=[NSData dataWithBytes:normals.data() length:normals.size()*sizeof(float)];
                SCNGeometrySource* normalSource=geometrySource(normalData,SCNGeometrySourceSemanticNormal,vertexCount,3);
                [sources insertObject:normalSource atIndex:1];
            }
            NSData* indexData=[NSData dataWithBytes:indices.data() length:indices.size()*sizeof(uint32_t)];
            NSInteger primitiveCount=primitive==SCNGeometryPrimitiveTypeLine?(NSInteger)(indices.size()/2):(primitive==SCNGeometryPrimitiveTypePoint?(NSInteger)indices.size():(NSInteger)(indices.size()/3));
            SCNGeometryElement* element=[SCNGeometryElement geometryElementWithData:indexData primitiveType:primitive primitiveCount:primitiveCount bytesPerIndex:sizeof(uint32_t)];
            geometry=[SCNGeometry geometryWithSources:sources elements:@[element]];
            // SceneKit derives the bounding volume from the vertex data. An artificial +-100000 box
            // made every node intersect the whole frustum, which confused culling and depth sorting.
            material=cachedMaterial(hasTexture,hasTexture?&textureIterator->second:nullptr,orthographic,darken,tiledUvs);
            geometry.materials=@[material];
            // Only lit geometry gets the custom vertex stage. Unlit draws - GUI, sky, terrain, the
            // water pass - already have their colour in the vertex source, and a geometry modifier
            // makes SceneKit take a slower custom path with no benefit.
            // The modifier carries per-draw fog as well as per-vertex lighting, so it is attached
            // whenever either is in use. Fog depth is the negated model-space z and the terrain fog
            // starts far beyond the coordinates a chunk is built in, so for terrain the factor is
            // exactly zero on every vertex: the modifier is then skipped and the geometry takes
            // SceneKit's stock material path, which is most of the frame's draw calls on watchOS.
            // The rare draw whose box does reach the fog range keeps the modifier unchanged.
            bool fogShows=false;
            if(caps[GL_FOG]&&!orthographic&&!darken&&missBoundsValid){
                fogShows=fogFactor(std::max(0.0f,-missMin[2]))>0.0f;
            }
            fogAttached=caps[GL_FOG]&&!orthographic&&(darken||fogShows);
            if(caps[GL_LIGHTING]||fogAttached)geometry.shaderModifiers=@{SCNShaderModifierEntryPointGeometry:lightingModifier()};
            if(cacheable){
                CachedGeometry entry;
                entry.geometry=geometry;entry.material=material;entry.vertexCount=vertexCount;entry.lastFrame=frameStamp;
                entry.textureVersion=currentTextureVersion;
                entry.overlay=overlay;
                entry.tiledUvs=tiledUvs;
                entry.fogAttached=fogAttached;
                if(missBoundsValid){
                    std::memcpy(entry.boundsMin,missMin,sizeof(entry.boundsMin));
                    std::memcpy(entry.boundsMax,missMax,sizeof(entry.boundsMax));
                    entry.boundsValid=true;
                }
                geometryCache[key]=entry;
                cacheStored++;
            }
            // Which stream draws still rebuild their geometry: only logged for a handful of frames
            // so the diagnostic does not drown the console of an auto-world run.
            if(stageDiagnostics&&(diagnosticFrame<10||diagnosticFrame%60==0)){
                NSLog(@"MCPE_MISS frame=%llu layer=%ld seq=%ld verts=%ld buffer=%u pointer=%p ortho=%d cacheable=%d",
                      (unsigned long long)diagnosticFrame,(long)layerCount,(long)drawSequence,(long)vertexCount,vertex.buffer,vertex.pointer,orthographic?1:0,cacheable?1:0);
            }
            scnSeconds+=NSDate.timeIntervalSinceReferenceDate-sceneStarted;

            if(dumpFrames>0){
                float minX=1e30f,maxX=-1e30f,minY=1e30f,maxY=-1e30f;
                for(size_t index=0;index+2<positions.size();index+=3){
                    float x=positions[index],y=positions[index+1];
                    minX=std::min(minX,x);maxX=std::max(maxX,x);
                    minY=std::min(minY,y);maxY=std::max(maxY,y);
                }
                // Where the geometry actually lands once SceneKit has applied the node transform and
                // the host camera has projected it, computed here so it can be compared with GL.
                float ndcMinX=1e30f,ndcMaxX=-1e30f,ndcMinY=1e30f,ndcMaxY=-1e30f,minDepth=1e30f,maxDepth=-1e30f;
                int behindCamera=0;
                for(size_t index=0;index+2<positions.size();index+=3){
                    Vec4 world=nodeTransform*Vec4{positions[index],positions[index+1],positions[index+2],1};
                    float depth=-world.z;
                    minDepth=std::min(minDepth,depth);maxDepth=std::max(maxDepth,depth);
                    if(depth<=0.0001f){behindCamera++;continue;}
                    float ndcX=world.x/(tanHalfFov*aspect*depth),ndcY=world.y/(tanHalfFov*depth);
                    ndcMinX=std::min(ndcMinX,ndcX);ndcMaxX=std::max(ndcMaxX,ndcX);
                    ndcMinY=std::min(ndcMinY,ndcY);ndcMaxY=std::max(ndcMaxY,ndcY);
                }
                NSLog(@"MCPE_GPUDUMP frame=%llu layer=%ld order=%ld mode=0x%x vertices=%ld ortho=%d depthWrite=%d depthRead=%d blend=%ld doubleSided=%d cull=%ld texture=%d depth=[%.4f %.4f] behind=%d ndcX=[%.3f %.3f] ndcY=[%.3f %.3f] trans=[%.4f %.4f %.4f] lighting=%d",
                    (unsigned long long)diagnosticFrame,(long)layerCount,(long)(layerCount*100000+drawSequence),mode,(long)vertexCount,orthographic?1:0,
                    material.writesToDepthBuffer?1:0,material.readsFromDepthBuffer?1:0,(long)material.blendMode,material.doubleSided?1:0,(long)material.cullMode,hasTexture?1:0,
                    minDepth,maxDepth,behindCamera,ndcMinX,ndcMaxX,ndcMinY,ndcMaxY,
                    nodeTransform.m[12],nodeTransform.m[13],nodeTransform.m[14],
                    caps[GL_LIGHTING]?1:0);
            }
        }

        if(geometry&&!material)material=geometry.materials.firstObject;
        const double tMiss=NSDate.timeIntervalSinceReferenceDate;
        missExtraSeconds+=(tMiss-tKey)-((packSeconds-packBefore)+(scnSeconds-scnBefore)+(materialSeconds-materialBefore));
        // The lighting and fog uniforms are per geometry, not per scene, so they are safe to set
        // here - but every set is a key-value-coded write that makes SceneKit rebuild part of its
        // shading state, and there are fifty draws a frame. Only a real change is pushed through.
        CachedGeometry* cached=nullptr;
        if(cacheable){
            auto iterator=geometryCache.find(key);
            if(iterator!=geometryCache.end())cached=&iterator->second;
        }
        // Frustum cull: a chunk that lies completely behind the camera or outside the side planes
        // costs nothing at all - no uniforms, no node update, no SceneKit work. The box comes from
        // the packed vertices (cache hit: the stored box, cache miss: the local one just computed).
        if(!orthographic){
            const float* boxMin=nullptr;const float* boxMax=nullptr;
            if(cached&&cached->boundsValid){boxMin=cached->boundsMin;boxMax=cached->boundsMax;}
            else if(missBoundsValid){boxMin=missMin;boxMax=missMax;}
            if(boxMin&&boxMax&&boxOutsideFrustum(nodeTransform,boxMin,boxMax,tanHalfFov,aspect,cameraNear)){
                if(cached)cached->lastFrame=frameStamp;
                culledDraws++;culledVertices+=(uint64_t)vertexCount;
                return;
            }
        }
        // Every draw that carries the modifier needs its arguments bound, including the fog ones:
        // a declared argument that was never set makes SceneKit reject the shader. The first draw
        // of a geometry binds everything; after that only the values that really changed are set.
        // Draws that skipped the modifier have no such arguments and are not touched at all.
        if(caps[GL_LIGHTING]||fogAttached){
            if(cached)syncLightingUniforms(geometry,modelView,cached);
            else bindLightingUniforms(geometry,modelView);
            const uint64_t fog=fogAttached?fogSignature():~0ull;
            if(cached)syncFogUniforms(geometry,cached,fog);
            else if(fogAttached)bindFogUniforms(geometry);
            else [geometry setValue:@(0.0f) forKey:@"mcpFogMode"];
        }
        const double tNode=NSDate.timeIntervalSinceReferenceDate;
        uniformSeconds+=tNode-tMiss;
        // Nodes are pooled and reused so SceneKit keeps the geometry resident. The node is hidden at
        // the start of the frame and shown here; the rendering order still encodes the GL layer band.
        SCNNode* node=nil;
        if(nodeCursor<nodePool.size())node=nodePool[nodeCursor];
        else{
            node=[SCNNode node];
            node.castsShadow=NO;
            [outerScene.rootNode addChildNode:node];
            nodePool.push_back(node);
            nodeStates.push_back(NodeState{});
        }
        NodeState& state=nodeStates[nodeCursor];
        nodeCursor++;
        // Every assignment makes SceneKit rebuild part of its render list, and most frames reuse the
        // same node with the same geometry. Only real changes are pushed through, and the comparison
        // happens against our own copy: reading a property back from SceneKit costs a call per draw
        // and fifty draws a frame is where the stutter came from.
        nodeSeconds-=NSDate.timeIntervalSinceReferenceDate;
        if(state.geometry!=geometry){node.geometry=geometry;state.geometry=geometry;}
        if(std::memcmp(&state.transform,&transform,sizeof(transform))!=0){node.transform=transform;state.transform=transform;}
        if(state.hidden){node.hidden=NO;state.hidden=false;}
        NSInteger order=layerCount*100000+drawSequence++;
        if(state.order!=order){node.renderingOrder=order;state.order=order;}
        nodeSeconds+=NSDate.timeIntervalSinceReferenceDate;
        if(orthographic&&diagnosticFrame==25&&boundTexture==4&&vertexCount<=120){
            NSMutableString* raw=[NSMutableString string];
            for(int index=0;index<count&&index<8;index++){
                CPUVertex value=vertexAt(first+index,vertexAttribute,texCoordAttribute,colorAttribute,normalAttribute);
                Vec4 uv=textureMatrix*Vec4{value.uv[0],value.uv[1],0,1};
                [raw appendFormat:@" [%d p=%.1f,%.1f uv=%.4f,%.4f c=%.2f,%.2f]",index,value.position[0],value.position[1],uv.x,uv.y,value.color[0],value.color[1]];
            }
            NSLog(@"MCPE_VERTS order=%ld count=%d vtx=%p vtype=%u stride=%d txc=%p ttype=%u tstride=%d col=%p ctype=%u cstride=%d %@",
                (long)(layerCount*100000+drawSequence),(int)count,vertex.pointer,(unsigned)vertex.type,(int)vertex.stride,
                texCoord.pointer,(unsigned)texCoord.type,(int)texCoord.stride,color.pointer,(unsigned)color.type,(int)color.stride,raw);
        }
        if(orthographic&&(diagnosticFrame==25||diagnosticFrame==60)){
            const TextureState* ts=(hasTexture?&textureIterator->second:nullptr);
            int texInk=-1,texWidth=0,texHeight=0,texObject=0,contentObject=0,dirty=0,inkTexels=0;
            if(ts){texWidth=ts->width;texHeight=ts->height;dirty=ts->dirty?1:0;texObject=ts->texture!=nil?1:0;
                if(!ts->pixels.empty()){const size_t texels=(size_t)ts->width*(size_t)ts->height;texInk=0;
                    for(size_t i=0;i<texels;i++){if(ts->pixels[i*4+3])texInk++;}
                    inkTexels=texInk;}
            }
            if(material&&material.diffuse.contents)contentObject=1;
            id contents=(material?material.diffuse.contents:nil);
            const void* contentsPointer=(__bridge const void*)contents;
            int isWhite=(contents==(id)whiteTexture)?1:0;
            int sameTexture=(ts&&contents==(id)ts->texture)?1:0;
            int isSKTexture=[contents isKindOfClass:[SKTexture class]]?1:0;
            CGSize textureSize=CGSizeMake(-1,-1);
            if(isSKTexture)textureSize=[(SKTexture*)contents size];
            int geometryHasMaterial=(geometry&&geometry.materials.count>0&&geometry.materials.firstObject==material)?1:0;
            NSLog(@"MCPE_ORTHOLOG frame=%llu order=%ld verts=%ld hasTex=%d tex=%u size=%dx%d ink=%d texObj=%d contents=%p isWhite=%d sameTex=%d isSKT=%d skeSize=%.0fx%.0f blend=%ld mag=%ld min=%ld mip=%ld wrapS=%ld wrapT=%ld geomMat=%d tiled=%d cutout=%d flags=%u",
                (unsigned long long)diagnosticFrame,(long)(layerCount*100000+drawSequence),(long)vertexCount,hasTexture?1:0,
                boundTexture,texWidth,texHeight,inkTexels,texObject,contentsPointer,isWhite,sameTexture,isSKTexture,textureSize.width,textureSize.height,
                material?(long)material.blendMode:-1,
                material?(long)material.diffuse.magnificationFilter:-1,material?(long)material.diffuse.minificationFilter:-1,material?(long)material.diffuse.mipFilter:-1,
                material?(long)material.diffuse.wrapS:-1,material?(long)material.diffuse.wrapT:-1,geometryHasMaterial,
                tiledUvs?1:0,cutout?1:0,key.flags);
        }
        if(orthographic&&stageDiagnostics&&!orthoLogged){
            orthoLogged=true;
            float minX=1e30f,maxX=-1e30f,minY=1e30f,maxY=-1e30f,minZ=1e30f,maxZ=-1e30f;
            for(int index=0;index<count;index++){
                CPUVertex value=vertexAt(first+index,vertexAttribute,texCoordAttribute,colorAttribute,normalAttribute);
                Vec4 world=nodeTransform*Vec4{value.position[0],value.position[1],value.position[2],1};
                minZ=std::min(minZ,world.z);maxZ=std::max(maxZ,world.z);
                if(world.z<-0.001f){
                    minX=std::min(minX,world.x);maxX=std::max(maxX,world.x);
                    minY=std::min(minY,world.y);maxY=std::max(maxY,world.y);
                }
            }
            NSLog(@"MCPE_ORTHO frame=%llu order=%ld verts=%ld geom=%p parent=%d hidden=%d read=%d write=%d twoSided=%d z=[%.3f %.3f] worldX=[%.3f %.3f] worldY=[%.3f %.3f] sceneChildren=%lu",
                (unsigned long long)diagnosticFrame,(long)(layerCount*100000+drawSequence),(long)vertexCount,(__bridge void*)geometry,
                node.parentNode!=nil?1:0,node.hidden?1:0,material.readsFromDepthBuffer?1:0,material.writesToDepthBuffer?1:0,material.doubleSided?1:0,
                minZ,maxZ,minX,maxX,minY,maxY,(unsigned long)outerScene.rootNode.childNodes.count);
        }
        emittedVertices+=(uint64_t)vertexCount;
        if(orthographic)orthographicDraws++;
        drawCalls++;
        tailSeconds+=NSDate.timeIntervalSinceReferenceDate-tNode;
    }

    void draw(GLenum mode,GLint first,GLsizei count){
        if(count<=0||(!vertex.pointer&&!vertex.buffer))return;
        NSTimeInterval drawStarted=NSDate.timeIntervalSinceReferenceDate;
        ensureLayer();
        if(layerCount<1||layerCount>8||!(bandMask&(1<<(layerCount-1))))return;
        const Mat4& modelView=modelViewStack.back();
        const Mat4& textureMatrix=textureStack.back();
        const Mat4& projection=projectionStack.back();
        // An orthographic projection keeps w at 1 for every vertex. Those are the 2D layers, and
        // they have to be told apart because their depth has no meaning as a camera distance.
        const bool orthographic=projection.m[3]==0&&projection.m[7]==0&&projection.m[11]==0&&projection.m[15]==1;
        // The vignette darkens the frame with dst * (1 - src). The colour is folded into the
        // multiplier texture instead, so the geometry must not multiply it in a second time.
        const bool darken=caps[GL_BLEND]&&blendSrc==GL_ZERO&&blendDst==GL_ONE_MINUS_SRC_COLOR;
        // "2 * source * destination": baked into a texture copy by makeMaterial, so the vertex
        // colour must stay neutral here too.
        const bool overlay=caps[GL_BLEND]&&blendSrc==GL_DST_COLOR&&blendDst==GL_SRC_COLOR;
        // glPolygonOffset is used by LevelRenderer to avoid z-fighting; approximate it by
        // nudging view-space depth away from the camera, since SceneKit exposes no polygon offset.
        float depthBias=0;
        if(caps[GL_POLYGON_OFFSET_FILL]||caps[GL_POLYGON_OFFSET_LINE])
            depthBias=-(polygonUnits*0.00001f+polygonFactor*0.00001f);
        const float tanHalfFov=std::tan(cameraFovDegrees*0.5f*3.14159265358979323846f/180.0f);
        const float aspect=(float)std::max(1,width)/(float)std::max(1,height);
        // Everything is kept strictly inside the camera frustum, so SceneKit never clips it.
        const float minimumDistance=cameraNear*1.1f,maximumDistance=cameraFar*0.95f;
        if(vertexMode==1){
            drawGpu(mode,first,count,modelView,projection,textureMatrix,orthographic,darken,tanHalfFov,aspect,minimumDistance);
            drawSeconds+=NSDate.timeIntervalSinceReferenceDate-drawStarted;
            return;
        }

        sourceVertices.clear();
        sourceVertices.reserve(count);
        // Everything the per-vertex loop needs is resolved once per draw.
        const ResolvedAttribute vertexAttribute=resolveAttribute(vertex,3);
        const ResolvedAttribute texCoordAttribute=resolveAttribute(texCoord,2);
        const ResolvedAttribute normalAttribute=resolveAttribute(normal,3);
        const ResolvedAttribute colorAttribute=resolveAttribute(color,std::min(4,color.size));
        const bool lightingEnabled=caps[GL_LIGHTING];
        const bool light0Enabled=caps[GL_LIGHT0];
        const bool light1Enabled=caps[GL_LIGHT1];
        // One matrix product instead of one per vertex: the clip position is what the projection
        // and the near-plane test both need.
        const Mat4 modelViewProjection=projection*modelView;
        // The CPU path bakes fog the same way the shader does, so both vertex paths agree.
        const bool fogOn=fogEnabled()&&!orthographic&&!darken;
        float lowestColorAlpha=1.0f,highestColorAlpha=0.0f;
        for(int index=0;index<count;index++){
            CPUVertex value=vertexAt(first+index,vertexAttribute,texCoordAttribute,colorAttribute,normalAttribute);
            ClipVertex out;
            // View space first, so lighting and fog see the same positions GL would.
            out.view=modelView*Vec4{value.position[0],value.position[1],value.position[2],1};
            out.clip=modelViewProjection*Vec4{value.position[0],value.position[1],value.position[2],1};
            // glColor is the fallback when no colour array is bound, matching the software rasterizer.
            Vec4 base=colorAttribute.enabled
                ?Vec4{value.color[0],value.color[1],value.color[2],value.color[3]}
                :currentColor;
            // Named vertexNormal to avoid shadowing the `normal` PointerState member.
            Vec4 vertexNormal=normalAttribute.enabled
                ?Vec4{value.normal[0],value.normal[1],value.normal[2],0}
                :currentNormal;
            Vec4 lit=litColor(base,out.view,vertexNormal,lightingEnabled,light0Enabled,light1Enabled);
            if(!darken&&!overlay){out.color[0]=lit.x;out.color[1]=lit.y;out.color[2]=lit.z;out.color[3]=lit.w;}
            if(darken||overlay){out.color[0]=out.color[1]=out.color[2]=out.color[3]=1;}
            if(fogOn){
                const float factor=fogFactor(-out.view.z);
                if(factor>0.0f){
                    out.color[0]+=(fogColor.x-out.color[0])*factor;
                    out.color[1]+=(fogColor.y-out.color[1])*factor;
                    out.color[2]+=(fogColor.z-out.color[2])*factor;
                }
            }
            lowestColorAlpha=std::min(lowestColorAlpha,out.color[3]);
            highestColorAlpha=std::max(highestColorAlpha,out.color[3]);
            out.normal[0]=value.normal[0];out.normal[1]=value.normal[1];out.normal[2]=value.normal[2];
            // Apply the texture matrix on the CPU; no shader needed for it.
            Vec4 uv=textureMatrix*Vec4{value.uv[0],value.uv[1],0,1};
            out.uv[0]=uv.x;out.uv[1]=uv.y;
            sourceVertices.push_back(out);
        }

        std::vector<float> positions,normals,colors,uvs;
        std::vector<uint32_t> indices;
        positions.reserve(count*3);normals.reserve(count*3);colors.reserve(count*4);uvs.reserve(count*2);
        indices.reserve(count);
        enum PrimitiveKind{kPolygon,kSegment,kPoint};
        SCNGeometryPrimitiveType primitive=SCNGeometryPrimitiveTypeTriangles;
        float nearestDepth=1e30f,farthestDepth=-1e30f,widestNdc=0;
        int verticesBeforeNear=0;

        // GL clips against the near plane before the perspective divide, and so must this: a
        // vertex behind the eye has no NDC position and would otherwise drag the whole triangle
        // to the middle of the screen. The plane is clip.z + clip.w >= 0, which is linear in the
        // view position, so it works for both perspective and orthographic projections.
        // The small bias keeps geometry that sits exactly on the near plane - the 2D GUI is
        // translated onto it on purpose - from being discarded by rounding.
        auto nearDistance=[](const ClipVertex& value)->float{return value.clip.z+value.clip.w+0.0001f;};
        auto emit=[&](const int* order,int orderCount,PrimitiveKind kind){
            clippedVertices.clear();
            if(kind==kPoint){
                if(nearDistance(sourceVertices[order[0]])>=0)clippedVertices.push_back(sourceVertices[order[0]]);
            }else if(kind==kSegment){
                const ClipVertex& a=sourceVertices[order[0]];
                const ClipVertex& b=sourceVertices[order[1]];
                float distanceA=nearDistance(a),distanceB=nearDistance(b);
                if(distanceA>=0&&distanceB>=0){clippedVertices.push_back(a);clippedVertices.push_back(b);}
                else if(distanceA>=0){clippedVertices.push_back(a);clippedVertices.push_back(lerpVertex(a,b,distanceA/(distanceA-distanceB)));}
                else if(distanceB>=0){clippedVertices.push_back(lerpVertex(a,b,distanceA/(distanceA-distanceB)));clippedVertices.push_back(b);}
            }else{
                for(int index=0;index<orderCount;index++){
                    const ClipVertex& current=sourceVertices[order[index]];
                    const ClipVertex& next=sourceVertices[order[(index+1)%orderCount]];
                    float distanceCurrent=nearDistance(current),distanceNext=nearDistance(next);
                    if(distanceCurrent>=0)clippedVertices.push_back(current);
                    if((distanceCurrent>=0)!=(distanceNext>=0)){
                        ClipVertex crossing=lerpVertex(current,next,distanceCurrent/(distanceCurrent-distanceNext));
                        crossing.clip=projection*crossing.view;
                        clippedVertices.push_back(crossing);
                    }
                }
                if(clippedVertices.size()<3)clippedVertices.clear();
            }
            if(clippedVertices.empty())return;
            if(clippedVertices.size()!=(size_t)orderCount)clippedPrimitives++;
            uint32_t base=(uint32_t)(positions.size()/3);
            for(const ClipVertex& value:clippedVertices){
                const Vec4& clip=value.clip;
                float inverse=clip.w>0.000001f?1.0f/clip.w:0.0f;
                widestNdc=std::max(widestNdc,std::max(std::fabs(clip.x*inverse),std::fabs(clip.y*inverse)));
                nearestDepth=std::min(nearestDepth,-value.view.z);
                farthestDepth=std::max(farthestDepth,-value.view.z);
                if(-value.view.z<minimumDistance)verticesBeforeNear++;
                Vec4 cameraSpace=projectToCamera(value.view,clip,orthographic,tanHalfFov,aspect,minimumDistance,maximumDistance);
                positions.insert(positions.end(),{cameraSpace.x,cameraSpace.y,cameraSpace.z+depthBias});
                normals.insert(normals.end(),{value.normal[0],value.normal[1],value.normal[2]});
                colors.insert(colors.end(),{value.color[0],value.color[1],value.color[2],value.color[3]});
                uvs.insert(uvs.end(),{value.uv[0],value.uv[1]});
            }
            if(kind==kPolygon){
                for(size_t index=1;index+1<clippedVertices.size();index++)
                    indices.insert(indices.end(),{base,base+(uint32_t)index,base+(uint32_t)index+1});
            }else if(kind==kSegment){
                indices.insert(indices.end(),{base,base+1});
            }else{
                indices.push_back(base);
            }
        };

        if(mode==GL_TRIANGLES){
            for(int index=0;index+2<count;index+=3){int order[3]={index,index+1,index+2};emit(order,3,kPolygon);}
        }else if(mode==GL_TRIANGLE_STRIP){
            // Odd triangles swap their first two vertices so the winding stays consistent.
            for(int index=0;index+2<count;index++){
                int order[3];
                if(index&1){order[0]=index+1;order[1]=index;order[2]=index+2;}
                else{order[0]=index;order[1]=index+1;order[2]=index+2;}
                emit(order,3,kPolygon);
            }
        }else if(mode==GL_TRIANGLE_FAN){
            for(int index=1;index+1<count;index++){int order[3]={0,index,index+1};emit(order,3,kPolygon);}
        }else if(mode==GL_QUADS){
            for(int index=0;index+3<count;index+=4){
                int firstTriangle[3]={index,index+1,index+2};
                int secondTriangle[3]={index,index+2,index+3};
                emit(firstTriangle,3,kPolygon);
                emit(secondTriangle,3,kPolygon);
            }
        }else if(mode==GL_LINES){
            primitive=SCNGeometryPrimitiveTypeLine;
            for(int index=0;index+1<count;index+=2){int order[2]={index,index+1};emit(order,2,kSegment);}
        }else if(mode==GL_LINE_STRIP){
            primitive=SCNGeometryPrimitiveTypeLine;
            for(int index=0;index+1<count;index++){int order[2]={index,index+1};emit(order,2,kSegment);}
        }else if(mode==GL_LINE_LOOP){
            primitive=SCNGeometryPrimitiveTypeLine;
            for(int index=0;index<count;index++){int order[2]={index,(index+1)%count};emit(order,2,kSegment);}
        }else if(mode==GL_POINTS){
            primitive=SCNGeometryPrimitiveTypePoint;
            for(int index=0;index<count;index++){int order[1]={index};emit(order,1,kPoint);}
        }else return;
        if(indices.empty())return;

        NSInteger vertexCount=(NSInteger)(positions.size()/3);
        emittedVertices+=(uint64_t)vertexCount;
        if(orthographic)orthographicDraws++;
        NSData* positionData=[NSData dataWithBytes:positions.data() length:positions.size()*sizeof(float)];
        NSData* normalData=[NSData dataWithBytes:normals.data() length:normals.size()*sizeof(float)];
        NSData* colorData=[NSData dataWithBytes:colors.data() length:colors.size()*sizeof(float)];
        NSData* uvData=[NSData dataWithBytes:uvs.data() length:uvs.size()*sizeof(float)];
        SCNGeometrySource* positionSource=geometrySource(positionData,SCNGeometrySourceSemanticVertex,vertexCount,3);
        SCNGeometrySource* normalSource=geometrySource(normalData,SCNGeometrySourceSemanticNormal,vertexCount,3);
        SCNGeometrySource* colorSource=geometrySource(colorData,SCNGeometrySourceSemanticColor,vertexCount,4);
        SCNGeometrySource* uvSource=geometrySource(uvData,SCNGeometrySourceSemanticTexcoord,vertexCount,2);
        NSData* indexData=[NSData dataWithBytes:indices.data() length:indices.size()*sizeof(uint32_t)];
        NSInteger primitiveCount=primitive==SCNGeometryPrimitiveTypeLine?(NSInteger)(indices.size()/2):(primitive==SCNGeometryPrimitiveTypePoint?(NSInteger)indices.size():(NSInteger)(indices.size()/3));
        SCNGeometryElement* element=[SCNGeometryElement geometryElementWithData:indexData primitiveType:primitive primitiveCount:primitiveCount bytesPerIndex:sizeof(uint32_t)];
        SCNGeometry* geometry=[SCNGeometry geometryWithSources:@[positionSource,normalSource,colorSource,uvSource] elements:@[element]];
        SCNVector3 minimum=SCNVector3Make(-100000,-100000,-100000),maximum=SCNVector3Make(100000,100000,100000);
        [geometry setBoundingBoxMin:&minimum max:&maximum];
        auto textureIterator=textures.find(boundTexture);
        if(textureIterator!=textures.end())ensureTexture(textureIterator->second);
        bool hasTexture=caps[GL_TEXTURE_2D]&&textureIterator!=textures.end()&&textureIterator->second.texture!=nil;
        SCNMaterial* material=makeMaterial(hasTexture,hasTexture?&textureIterator->second:nullptr,orthographic,darken,1);
        geometry.materials=@[material];
        // The one-shot geometry dump is off unless someone asks for it: it walks every vertex and
        // prints a line per draw for three frames, which showed up as a 120 ms stall at start-up.
        if(dumpRequested&&!dumpTriggered&&vertexCount>2000){dumpTriggered=true;dumpFrames=3;}
        if(dumpFrames>0){
            int cutoutTexels=0,solidTexels=0;
            if(hasTexture){
                const std::vector<uint8_t>& pixels=textureIterator->second.pixels;
                for(size_t index=3;index<pixels.size();index+=4){
                    if(pixels[index]<26)cutoutTexels++;
                    else if(pixels[index]>230)solidTexels++;
                }
            }
            NSLog(@"MCPE_DUMP frame=%llu prevStage=%s order=%ld mode=0x%x count=%d vertices=%ld ortho=%d near=%.3f far=%.3f widestNdc=%.2f beforeNear=%d depthWrite=%d depthRead=%d cull=%d doubleSided=%d blend=%ld texture=%d textureSize=%dx%d cutoutTexels=%d solidTexels=%d alphaTest=%d alphaFunc=0x%x alphaRef=%.2f colorAlpha=[%.2f %.2f] fog=%d fogMode=0x%x fogStart=%.1f fogEnd=%.1f proj=[%.4f %.4f %.4f %.4f %.4f] mv=[%.3f %.3f %.3f]",
                (unsigned long long)diagnosticFrame,currentStage,(long)(layerCount*100000+drawSequence),mode,count,(long)vertexCount,orthographic?1:0,
                nearestDepth,farthestDepth,widestNdc,verticesBeforeNear,
                material.writesToDepthBuffer?1:0,material.readsFromDepthBuffer?1:0,
                material.cullMode==SCNCullModeFront?1:0,material.doubleSided?1:0,(long)material.blendMode,hasTexture?1:0,
                hasTexture?textureIterator->second.width:0,hasTexture?textureIterator->second.height:0,cutoutTexels,solidTexels,
                caps[GL_ALPHA_TEST]?1:0,alphaFunc,alphaRef,lowestColorAlpha,highestColorAlpha,
                caps[GL_FOG]?1:0,fogMode,fogStart,fogEnd,
                projection.m[0],projection.m[5],projection.m[10],projection.m[14],projection.m[11],
                modelView.m[12],modelView.m[13],modelView.m[14]);
        }
        SCNNode* node=[SCNNode nodeWithGeometry:geometry];
        // Each GL layer becomes an order band so later layers draw over earlier ones, matching
        // the depth clears the game issues between passes.
        node.renderingOrder=layerCount*100000+drawSequence++;
        node.castsShadow=NO;
        [outerScene.rootNode addChildNode:node];
        drawCalls++;
        drawSeconds+=NSDate.timeIntervalSinceReferenceDate-drawStarted;
    }

    void upload(TextureState& texture,int x,int y,int w,int h,GLenum format,GLenum type,const void* pixels,bool allocateTexture){
        NSTimeInterval uploadStarted=NSDate.timeIntervalSinceReferenceDate;
        uploadCalls++;
        if(w<0||h<0||x<0||y<0||(!allocateTexture&&(x+w>texture.width||y+h>texture.height))){error=GL_INVALID_VALUE;uploadSeconds+=NSDate.timeIntervalSinceReferenceDate-uploadStarted;return;}
        if(allocateTexture){
            texture.width=w;texture.height=h;
            texture.pixels.assign((size_t)std::max(0,w)*std::max(0,h)*4,0);
            texture.cutout=nil;texture.cutoutSignature=0;texture.cutoutReference=-1;
        }
        if(w==0||h==0)return;
        auto rgba=rgbaPixels(w,h,format,type,pixels);
        for(int row=0;row<h;row++)std::memcpy(texture.pixels.data()+((size_t)(y+row)*texture.width+x)*4,rgba.data()+(size_t)row*w*4,(size_t)w*4);
        // Atlases only. Filling the transparent texels once per upload keeps every later sample -
        // point sampling on a tile border as well as the mip chain - free of the black they store.
        if(allocateTexture&&texture.width>=64&&texture.height>=64)bleedTransparentTexels(texture);
        texture.dirty=true;
        // The version is bumped by ensureTexture once the SKTexture behind it is actually rebuilt,
        // not here: an upload is not a visible change until the texture object catches up.
        // The alpha stamp only keys the cut-out mask. It used to be a rolling hash over a sample of
        // the atlas, which changed on every animated frame: the mask, and the material carrying it,
        // were then rebuilt ten times a frame - about twelve milliseconds of the frame, plus a spike
        // whenever a full re-bake happened. Counts of surviving and opaque texels describe the same
        // mask and do not move when the animation scrolls colours through it.
        uint32_t surviving=0,solid=0,faded=0;
        const size_t texels=texture.pixels.size()/4;
        const size_t stride=texels>4096?4:1;
        for(size_t index=0;index<texels;index+=stride){
            const uint8_t alpha=texture.pixels[index*4+3];
            if(alpha>26)surviving++;
            if(alpha>128)faded++;
            if(alpha>230)solid++;
        }
        const uint32_t signature=surviving*2654435761u+faded*40503u+solid;
        if(signature!=texture.alphaSignature){
            texture.alphaSignature=signature;
        }
        darkenTexture=nil;darkenTextureKey=0;
        uploadSeconds+=NSDate.timeIntervalSinceReferenceDate-uploadStarted;
    }

    static int componentSize(GLenum type){return(type==GL_BYTE||type==GL_UNSIGNED_BYTE)?1:((type==GL_SHORT||type==GL_UNSIGNED_SHORT)?2:4);}
    static float component(const uint8_t* pointer,GLenum type,bool normalized){
        if(!pointer)return 0;
        if(type==GL_FLOAT){float value;std::memcpy(&value,pointer,4);return value;}
        if(type==GL_BYTE){int8_t value;std::memcpy(&value,pointer,1);return normalized?std::max(-1.f,value/127.f):(float)value;}
        if(type==GL_UNSIGNED_BYTE)return normalized?*pointer/255.f:(float)*pointer;
        if(type==GL_SHORT){int16_t value;std::memcpy(&value,pointer,2);return normalized?std::max(-1.f,value/32767.f):(float)value;}
        if(type==GL_UNSIGNED_SHORT){uint16_t value;std::memcpy(&value,pointer,2);return normalized?value/65535.f:(float)value;}
        if(type==GL_FIXED){int32_t value;std::memcpy(&value,pointer,4);return value/65536.f;}
        return 0;
    }
    const uint8_t* bytesFor(const PointerState& state,GLint index,GLsizei dataSize){
        GLsizei stride=state.stride?state.stride:dataSize;
        size_t offset=(size_t)(intptr_t)state.pointer+(size_t)index*stride;
        if(state.buffer){
            auto iterator=buffers.find(state.buffer);
            if(iterator==buffers.end()||offset+(size_t)dataSize>iterator->second.bytes.size()){invalidVertexReads++;return nullptr;}
            return iterator->second.bytes.data()+offset;
        }
        if(!state.pointer)return nullptr;
        return(const uint8_t*)state.pointer+(size_t)index*stride;
    }
    static std::vector<uint8_t> rgbaPixels(GLsizei w,GLsizei h,GLenum format,GLenum type,const void* data){
        std::vector<uint8_t> output((size_t)std::max(0,w)*std::max(0,h)*4,255);
        if(!data||w<=0||h<=0)return output;
        int channels=format==GL_RGBA?4:(format==GL_RGB?3:(format==GL_LUMINANCE_ALPHA?2:1));
        for(size_t index=0;index<(size_t)w*h;index++){
            uint8_t* destination=&output[index*4];
            if(type==GL_UNSIGNED_SHORT_5_6_5){uint16_t value;std::memcpy(&value,(const uint8_t*)data+index*2,2);destination[0]=((value>>11)&31)*255/31;destination[1]=((value>>5)&63)*255/63;destination[2]=(value&31)*255/31;continue;}
            if(type==GL_UNSIGNED_SHORT_4_4_4_4){uint16_t value;std::memcpy(&value,(const uint8_t*)data+index*2,2);destination[0]=((value>>12)&15)*17;destination[1]=((value>>8)&15)*17;destination[2]=((value>>4)&15)*17;destination[3]=(value&15)*17;continue;}
            if(type==GL_UNSIGNED_SHORT_5_5_5_1){uint16_t value;std::memcpy(&value,(const uint8_t*)data+index*2,2);destination[0]=((value>>11)&31)*255/31;destination[1]=((value>>6)&31)*255/31;destination[2]=((value>>1)&31)*255/31;destination[3]=(value&1)?255:0;continue;}
            const uint8_t* source=(const uint8_t*)data+index*channels;
            if(format==GL_LUMINANCE){destination[0]=destination[1]=destination[2]=source[0];destination[3]=255;}
            else if(format==GL_LUMINANCE_ALPHA){destination[0]=destination[1]=destination[2]=source[0];destination[3]=source[1];}
            else if(format==GL_ALPHA){destination[0]=destination[1]=destination[2]=255;destination[3]=source[0];}
            else{for(int channel=0;channel<channels;channel++)destination[channel]=source[channel];if(channels==3)destination[3]=255;}
        }
        return output;
    }
};
static Context* g=nullptr;
static bool record(const std::function<void()>& function){if(!g||!g->recordingList||g->replaying)return false;g->lists[g->recordingList].commands.push_back(function);return true;}
static void setError(GLenum value){if(g&&g->error==GL_NO_ERROR)g->error=value;}
static void replay(GLuint id){if(!g)return;auto iterator=g->lists.find(id);if(iterator==g->lists.end())return;NSTimeInterval started=NSDate.timeIntervalSinceReferenceDate;g->replayCalls++;bool previous=g->replaying;g->replaying=true;auto commands=iterator->second.commands;for(auto& command:commands)command();g->replaying=previous;g->replaySeconds+=NSDate.timeIntervalSinceReferenceDate-started;}
}

extern "C" {
int WatchGLCreateContext(int w,int h){if(g){delete g;g=nullptr;}g=new Context();if(!g->initialize(w,h)){delete g;g=nullptr;return 0;}return 1;}
void WatchGLResize(int w,int h){if(g)g->resize(w,h);}
void WatchGLBeginFrame(void){if(g)g->beginFrame();}
// Publish the frame: everything the frame did not draw is hidden here, so the scene the host shows
// is always one complete frame and never an empty or half-built one.
void WatchGLFinishFrame(void){if(g)g->finishFrame();}
int WatchGLEndFrame(uint8_t* pixels,int byteCount){if(!g||!pixels||byteCount<g->width*g->height*4)return 0;std::memset(pixels,0,g->width*g->height*4);for(int index=3;index<g->width*g->height*4;index+=4)pixels[index]=255;return 1;}
void* WatchGLGetScene(void){return g?(__bridge void*)g->outerScene:nullptr;}
void* WatchGLGetCamera(void){return g?(__bridge void*)g->cameraNode:nullptr;}
void WatchGLDestroyContext(void){
    if(!g)return;
    // A teardown in the middle of a frame must not leave an open transaction behind.
    if(g->transactionOpen){
        [SCNTransaction commit];
        g->transactionOpen=false;
    }
    delete g;g=nullptr;
}
int WatchGLWidth(void){return g?g->width:0;}
int WatchGLHeight(void){return g?g->height:0;}
uint64_t WatchGLInvalidVertexReads(void){return g?g->invalidVertexReads:0;}
void WatchGLSetStageDiagnostics(int enabled){if(g)g->stageDiagnostics=enabled!=0;}
void WatchGLSetDumpEnabled(int enabled){if(g)g->dumpRequested=enabled!=0;}
void WatchGLSetAlphaTestMode(int mode){if(g)g->alphaTestMode=mode;}
void WatchGLSetVertexMode(int mode){if(g)g->vertexMode=mode;}
void WatchGLSetBandMask(int mask){if(g)g->bandMask=mask;}
void WatchGLStage(const char* stage){if(g){g->currentStage=stage?stage:"unknown";if(g->stageDiagnostics)NSLog(@"MCPE_STAGE_SCENE frame=%llu stage=%s drawCalls=%llu layers=%ld orthoDraws=%llu clipped=%llu vertices=%llu drawSeconds=%.3f replaySeconds=%.3f replayCalls=%llu uploadSeconds=%.3f uploadCalls=%llu bufferSeconds=%.3f bufferCalls=%llu cacheHits=%llu cacheMisses=%llu cacheNoBuffer=%llu cacheNoBytes=%llu cacheStored=%llu packSeconds=%.3f packedVertices=%llu scnSeconds=%.3f materialSeconds=%.3f nodeSeconds=%.3f preSeconds=%.3f missExtraSeconds=%.3f uniformSeconds=%.3f tailSeconds=%.3f culledDraws=%llu culledVertices=%llu",(unsigned long long)g->diagnosticFrame,g->currentStage,(unsigned long long)g->drawCalls,(long)g->layerCount,(unsigned long long)g->orthographicDraws,(unsigned long long)g->clippedPrimitives,(unsigned long long)g->emittedVertices,g->drawSeconds,g->replaySeconds,(unsigned long long)g->replayCalls,g->uploadSeconds,(unsigned long long)g->uploadCalls,g->bufferSeconds,(unsigned long long)g->bufferCalls,(unsigned long long)g->cacheHits,(unsigned long long)g->cacheMisses,(unsigned long long)g->cacheNoBuffer,(unsigned long long)g->cacheNoBytes,(unsigned long long)g->cacheStored,g->packSeconds,(unsigned long long)g->packedVertices,g->scnSeconds,g->materialSeconds,g->nodeSeconds,g->preSeconds,g->missExtraSeconds,g->uniformSeconds,g->tailSeconds,(unsigned long long)g->culledDraws,(unsigned long long)g->culledVertices);}}
void glAlphaFunc(GLenum function,GLfloat reference){if(record([=]{glAlphaFunc(function,reference);}))return;if(g){g->alphaFunc=function;g->alphaRef=reference;}}
void glBindBuffer(GLenum target,GLuint buffer){if(record([=]{glBindBuffer(target,buffer);}))return;if(g&&target==GL_ARRAY_BUFFER)g->boundBuffer=buffer;}
void glBindTexture(GLenum target,GLuint texture){if(record([=]{glBindTexture(target,texture);}))return;if(g&&target==GL_TEXTURE_2D)g->boundTexture=texture;}
void glBlendFunc(GLenum source,GLenum destination){if(record([=]{glBlendFunc(source,destination);}))return;if(g){g->blendSrc=source;g->blendDst=destination;}}
void glBufferData(GLenum target,GLsizeiptr size,const void* data,GLenum){if(!g||target!=GL_ARRAY_BUFFER||size<0){setError(GL_INVALID_VALUE);return;}NSTimeInterval started=NSDate.timeIntervalSinceReferenceDate;g->bufferCalls++;auto& buffer=g->buffers[g->boundBuffer];buffer.bytes.resize(size);if(data&&size)std::memcpy(buffer.bytes.data(),data,size);buffer.dirty=true;buffer.lastUploadFrame=g->frameStamp;g->bufferSeconds+=NSDate.timeIntervalSinceReferenceDate-started;}
void glBufferSubData(GLenum target,GLintptr offset,GLsizeiptr size,const void* data){if(!g||target!=GL_ARRAY_BUFFER)return;NSTimeInterval started=NSDate.timeIntervalSinceReferenceDate;g->bufferCalls++;auto& buffer=g->buffers[g->boundBuffer];auto& bytes=buffer.bytes;if(offset<0||size<0||offset+size>(GLintptr)bytes.size()){setError(GL_INVALID_VALUE);g->bufferSeconds+=NSDate.timeIntervalSinceReferenceDate-started;return;}if(data)std::memcpy(bytes.data()+offset,data,size);buffer.dirty=true;buffer.lastUploadFrame=g->frameStamp;g->bufferSeconds+=NSDate.timeIntervalSinceReferenceDate-started;}
void glCallList(GLuint id){if(record([=]{glCallList(id);}))return;replay(id);}
void glCallLists(GLsizei count,GLenum type,const GLvoid* pointer){std::vector<GLuint> ids;for(int index=0;index<count;index++){if(type==GL_UNSIGNED_INT)ids.push_back(((const GLuint*)pointer)[index]);else if(type==GL_UNSIGNED_BYTE)ids.push_back(((const GLubyte*)pointer)[index]);else if(type==GL_INT)ids.push_back(((const GLint*)pointer)[index]);}if(record([ids]{for(GLuint id:ids)replay(id);}))return;for(GLuint id:ids)replay(id);}
void glClear(GLbitfield mask){if(record([=]{glClear(mask);}))return;if(g)g->clear(mask);}
void glClearColor(GLfloat red,GLfloat green,GLfloat blue,GLfloat alpha){if(record([=]{glClearColor(red,green,blue,alpha);}))return;if(g)g->clearColorValue={red,green,blue,alpha};}
void glClearDepthf(GLfloat depth){if(record([=]{glClearDepthf(depth);}))return;if(g)g->clearDepthValue=depth;}
void glColor3f(GLfloat red,GLfloat green,GLfloat blue){glColor4f(red,green,blue,1);}
void glColor4f(GLfloat red,GLfloat green,GLfloat blue,GLfloat alpha){if(record([=]{glColor4f(red,green,blue,alpha);}))return;if(g)g->currentColor={red,green,blue,alpha};}
void glColorMask(GLboolean red,GLboolean green,GLboolean blue,GLboolean alpha){if(record([=]{glColorMask(red,green,blue,alpha);}))return;if(g){g->colorMask[0]=red;g->colorMask[1]=green;g->colorMask[2]=blue;g->colorMask[3]=alpha;}}
void glColorMaterial(GLenum face,GLenum mode){if(record([=]{glColorMaterial(face,mode);}))return;}
void glColorPointer(GLint size,GLenum type,GLsizei stride,const void* pointer){if(record([=]{glColorPointer(size,type,stride,pointer);}))return;if(g)g->color={size,type,stride,pointer,g->boundBuffer,g->color.enabled};}
void glCompressedTexImage2D(GLenum,GLint,GLenum,GLsizei,GLsizei,GLint,GLsizei,const void*){setError(GL_INVALID_OPERATION);}
void glCullFace(GLenum mode){if(record([=]{glCullFace(mode);}))return;if(g)g->cullFace=mode;}
void glDeleteBuffers(GLsizei count,const GLuint* ids){if(g)for(int index=0;index<count;index++)g->buffers.erase(ids[index]);}
void glDeleteLists(GLuint id,GLsizei count){if(g)for(int index=0;index<count;index++)g->lists.erase(id+index);}
void glDeleteTextures(GLsizei count,const GLuint* ids){if(g)for(int index=0;index<count;index++)g->textures.erase(ids[index]);}
void glDepthFunc(GLenum function){if(record([=]{glDepthFunc(function);}))return;if(g)g->depthFunc=function;}
void glDepthMask(GLboolean flag){if(record([=]{glDepthMask(flag);}))return;if(g)g->depthMask=flag;}
void glDepthRangef(GLfloat nearValue,GLfloat farValue){if(record([=]{glDepthRangef(nearValue,farValue);}))return;if(g){g->depthNear=nearValue;g->depthFar=farValue;}}
void glDisable(GLenum capability){if(record([=]{glDisable(capability);}))return;if(g)g->caps[capability]=false;}
void glDisableClientState(GLenum array){if(record([=]{glDisableClientState(array);}))return;if(!g)return;if(array==GL_VERTEX_ARRAY)g->vertex.enabled=false;else if(array==GL_TEXTURE_COORD_ARRAY)g->texCoord.enabled=false;else if(array==GL_COLOR_ARRAY)g->color.enabled=false;else if(array==GL_NORMAL_ARRAY)g->normal.enabled=false;}
void glDrawArrays(GLenum mode,GLint first,GLsizei count){if(record([=]{glDrawArrays(mode,first,count);}))return;if(g)g->draw(mode,first,count);}
void glEnable(GLenum capability){if(record([=]{glEnable(capability);}))return;if(g)g->caps[capability]=true;}
void glEnableClientState(GLenum array){if(record([=]{glEnableClientState(array);}))return;if(!g)return;if(array==GL_VERTEX_ARRAY)g->vertex.enabled=true;else if(array==GL_TEXTURE_COORD_ARRAY)g->texCoord.enabled=true;else if(array==GL_COLOR_ARRAY)g->color.enabled=true;else if(array==GL_NORMAL_ARRAY)g->normal.enabled=true;}
void glEndList(void){if(g)g->recordingList=0;}
void glFinish(void){}
void glFlush(void){}
void glFogf(GLenum parameter,GLfloat value){if(record([=]{glFogf(parameter,value);}))return;if(!g)return;if(parameter==GL_FOG_START)g->fogStart=value;else if(parameter==GL_FOG_END)g->fogEnd=value;else if(parameter==GL_FOG_DENSITY)g->fogDensity=value;else if(parameter==GL_FOG_MODE)g->fogMode=(GLenum)value;}
void glFogfv(GLenum parameter,const GLfloat* values){if(parameter==GL_FOG_COLOR){Vec4 value{values[0],values[1],values[2],values[3]};if(record([=]{float copy[4]={value.x,value.y,value.z,value.w};glFogfv(parameter,copy);}))return;if(g)g->fogColor=value;}else glFogf(parameter,*values);}
void glFogi(GLenum parameter,GLint value){glFogf(parameter,(GLfloat)value);}
void glFogx(GLenum parameter,GLfixed value){glFogf(parameter,parameter==GL_FOG_MODE?(GLfloat)value:value/65536.f);}
void glFrontFace(GLenum mode){if(record([=]{glFrontFace(mode);}))return;if(g)g->frontFace=mode;}
void glGenBuffers(GLsizei count,GLuint* ids){if(g)for(int index=0;index<count;index++){ids[index]=g->nextBuffer++;g->buffers[ids[index]]={};}}
GLuint glGenLists(GLsizei count){if(!g||count<=0)return 0;GLuint id=g->nextList;g->nextList+=count;return id;}
void glGenTextures(GLsizei count,GLuint* ids){if(g)for(int index=0;index<count;index++){ids[index]=g->nextTexture++;g->textures[ids[index]]=TextureState{};}}
GLenum glGetError(void){if(!g)return GL_NO_ERROR;GLenum value=g->error;g->error=GL_NO_ERROR;return value;}
void glGetFloatv(GLenum parameter,GLfloat* destination){if(!g)return;if(parameter==GL_MODELVIEW_MATRIX)std::memcpy(destination,g->modelViewStack.back().m,64);else if(parameter==GL_PROJECTION_MATRIX)std::memcpy(destination,g->projectionStack.back().m,64);else if(parameter==GL_TEXTURE_MATRIX)std::memcpy(destination,g->textureStack.back().m,64);else if(parameter==GL_CURRENT_COLOR){destination[0]=g->currentColor.x;destination[1]=g->currentColor.y;destination[2]=g->currentColor.z;destination[3]=g->currentColor.w;}else if(parameter==GL_FOG_COLOR){destination[0]=g->fogColor.x;destination[1]=g->fogColor.y;destination[2]=g->fogColor.z;destination[3]=g->fogColor.w;}}
void glGetIntegerv(GLenum parameter,GLint* destination){if(!g)return;if(parameter==GL_VIEWPORT)for(int index=0;index<4;index++)destination[index]=g->viewport[index];else if(parameter==GL_SCISSOR_BOX)for(int index=0;index<4;index++)destination[index]=g->scissor[index];else if(parameter==GL_TEXTURE_BINDING_2D)*destination=g->boundTexture;else if(parameter==GL_MAX_TEXTURE_SIZE)*destination=4096;else if(parameter==GL_MAX_LIGHTS)*destination=2;}
const GLubyte* glGetString(GLenum name){if(name==GL_VENDOR)return(const GLubyte*)"Apple";if(name==GL_RENDERER)return(const GLubyte*)"SpriteKit and SceneKit GPU renderer";if(name==GL_VERSION)return(const GLubyte*)"OpenGL ES-CM 1.1 SceneKit compatibility";return(const GLubyte*)"";}
void glHint(GLenum,GLenum){}
void glLightfv(GLenum light,GLenum parameter,const GLfloat* values){Vec4 value{values[0],values[1],values[2],parameter==GL_POSITION?values[3]:1};if(record([=]{float copy[4]={value.x,value.y,value.z,value.w};glLightfv(light,parameter,copy);}))return;if(!g)return;int index=light-GL_LIGHT0;if(index<0||index>1)return;if(parameter==GL_POSITION)g->lights[index].position=g->modelViewStack.back()*value;else if(parameter==GL_DIFFUSE)g->lights[index].diffuse=value;else if(parameter==GL_AMBIENT)g->lights[index].ambient=value;else if(parameter==GL_SPECULAR)g->lights[index].specular=value;}
void glLightModelfv(GLenum parameter,const GLfloat* values){Vec4 value{values[0],values[1],values[2],values[3]};if(record([=]{float copy[4]={value.x,value.y,value.z,value.w};glLightModelfv(parameter,copy);}))return;if(g&&parameter==GL_LIGHT_MODEL_AMBIENT)g->globalAmbient=value;}
void glLineWidth(GLfloat){}
void glLoadIdentity(void){if(record([]{glLoadIdentity();}))return;if(g)g->matrix()=Mat4{};}
void glLoadMatrixf(const GLfloat* matrix){std::array<GLfloat,16> copy;std::memcpy(copy.data(),matrix,64);if(record([=]{glLoadMatrixf(copy.data());}))return;if(g)g->matrix()=fromGL(matrix);}
void glMatrixMode(GLenum mode){if(record([=]{glMatrixMode(mode);}))return;if(g)g->matrixMode=mode;}
void glMultMatrixf(const GLfloat* matrix){std::array<GLfloat,16> copy;std::memcpy(copy.data(),matrix,64);if(record([=]{glMultMatrixf(copy.data());}))return;if(g)g->matrix()=g->matrix()*fromGL(matrix);}
void glNewList(GLuint id,GLenum){if(g){g->lists[id].commands.clear();g->recordingList=id;}}
void glNormal3f(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glNormal3f(x,y,z);}))return;if(g)g->currentNormal={x,y,z,0};}
void glNormalPointer(GLenum type,GLsizei stride,const void* pointer){if(record([=]{glNormalPointer(type,stride,pointer);}))return;if(g){g->normal.type=type;g->normal.stride=stride;g->normal.pointer=pointer;g->normal.buffer=g->boundBuffer;}}
void glOrthof(GLfloat left,GLfloat right,GLfloat bottom,GLfloat top,GLfloat nearValue,GLfloat farValue){if(record([=]{glOrthof(left,right,bottom,top,nearValue,farValue);}))return;Mat4 matrix;matrix.m[0]=2/(right-left);matrix.m[5]=2/(top-bottom);matrix.m[10]=-2/(farValue-nearValue);matrix.m[12]=-(right+left)/(right-left);matrix.m[13]=-(top+bottom)/(top-bottom);matrix.m[14]=-(farValue+nearValue)/(farValue-nearValue);if(g)g->matrix()=g->matrix()*matrix;}
void glPolygonMode(GLenum,GLenum){}
void glPolygonOffset(GLfloat factor,GLfloat units){if(record([=]{glPolygonOffset(factor,units);}))return;if(g){g->polygonFactor=factor;g->polygonUnits=units;}}
void glPopMatrix(void){if(record([]{glPopMatrix();}))return;if(g&&g->stack().size()>1)g->stack().pop_back();else setError(GL_STACK_UNDERFLOW);}
void glPushMatrix(void){if(record([]{glPushMatrix();}))return;if(!g)return;if(g->stack().size()>=32){setError(GL_STACK_OVERFLOW);return;}g->stack().push_back(g->stack().back());}
void glReadPixels(GLint,GLint,GLsizei w,GLsizei h,GLenum format,GLenum type,void* pointer){if(format!=GL_RGBA||type!=GL_UNSIGNED_BYTE){setError(GL_INVALID_OPERATION);return;}if(pointer&&w>0&&h>0)std::memset(pointer,0,(size_t)w*h*4);}
void glRotatef(GLfloat angle,GLfloat x,GLfloat y,GLfloat z){if(record([=]{glRotatef(angle,x,y,z);}))return;if(g)g->matrix()=g->matrix()*rotation(angle,x,y,z);}
void glScalef(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glScalef(x,y,z);}))return;if(g)g->matrix()=g->matrix()*scale(x,y,z);}
void glScissor(GLint x,GLint y,GLsizei w,GLsizei h){if(record([=]{glScissor(x,y,w,h);}))return;if(g){g->scissor[0]=x;g->scissor[1]=y;g->scissor[2]=w;g->scissor[3]=h;}}
void glShadeModel(GLenum){}
void glTexCoordPointer(GLint size,GLenum type,GLsizei stride,const void* pointer){if(record([=]{glTexCoordPointer(size,type,stride,pointer);}))return;if(g)g->texCoord={size,type,stride,pointer,g->boundBuffer,g->texCoord.enabled};}
void glTexImage2D(GLenum target,GLint level,GLenum internal,GLsizei w,GLsizei h,GLint border,GLenum format,GLenum type,const void* pixels){if(record([=]{glTexImage2D(target,level,internal,w,h,border,format,type,pixels);}))return;if(!g||target!=GL_TEXTURE_2D||level!=0||border!=0){setError(GL_INVALID_VALUE);return;}g->upload(g->textures[g->boundTexture],0,0,w,h,format,type,pixels,true);}
void glTexParameteri(GLenum target,GLenum parameter,GLint value){if(record([=]{glTexParameteri(target,parameter,value);}))return;if(!g||target!=GL_TEXTURE_2D)return;auto& texture=g->textures[g->boundTexture];if(parameter==GL_TEXTURE_MIN_FILTER)texture.minFilter=value;else if(parameter==GL_TEXTURE_MAG_FILTER)texture.magFilter=value;else if(parameter==GL_TEXTURE_WRAP_S)texture.wrapS=value;else if(parameter==GL_TEXTURE_WRAP_T)texture.wrapT=value;}
void glTexSubImage2D(GLenum target,GLint level,GLint x,GLint y,GLsizei w,GLsizei h,GLenum format,GLenum type,const void* pixels){if(record([=]{glTexSubImage2D(target,level,x,y,w,h,format,type,pixels);}))return;if(!g||target!=GL_TEXTURE_2D||level!=0){setError(GL_INVALID_VALUE);return;}auto iterator=g->textures.find(g->boundTexture);if(iterator!=g->textures.end())g->upload(iterator->second,x,y,w,h,format,type,pixels,false);}
void glTranslatef(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glTranslatef(x,y,z);}))return;if(g)g->matrix()=g->matrix()*translation(x,y,z);}
void glVertexPointer(GLint size,GLenum type,GLsizei stride,const void* pointer){if(record([=]{glVertexPointer(size,type,stride,pointer);}))return;if(g)g->vertex={size,type,stride,pointer,g->boundBuffer,g->vertex.enabled};}
void glViewport(GLint x,GLint y,GLsizei w,GLsizei h){if(record([=]{glViewport(x,y,w,h);}))return;if(g){g->viewport[0]=x;g->viewport[1]=y;g->viewport[2]=w;g->viewport[3]=h;}}
}
