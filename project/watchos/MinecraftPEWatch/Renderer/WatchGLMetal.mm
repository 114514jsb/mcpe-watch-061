#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include "WatchGLRenderer.h"
#include "WatchMetalTypes.h"
#include <GLES/gl.h>
#include <simd/simd.h>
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

namespace {
static float clampf(float value, float low, float high) { return std::max(low, std::min(high, value)); }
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
    for(int column=0;column<4;column++) for(int row=0;row<4;row++) {
        float value=0;
        for(int k=0;k<4;k++) value+=a.m[k*4+row]*b.m[column*4+k];
        result.m[column*4+row]=value;
    }
    return result;
}
static Mat4 fromGL(const GLfloat* values) { Mat4 result; std::memcpy(result.m,values,64); return result; }
static Mat4 translation(float x,float y,float z) { Mat4 result; result.m[12]=x;result.m[13]=y;result.m[14]=z;return result; }
static Mat4 scale(float x,float y,float z) { Mat4 result;result.m[0]=x;result.m[5]=y;result.m[10]=z;return result; }
static Mat4 rotation(float angle,float x,float y,float z) {
    float length=std::sqrt(x*x+y*y+z*z);if(!length)return{};
    x/=length;y/=length;z/=length;
    float radians=angle*3.14159265358979323846f/180,c=std::cos(radians),s=std::sin(radians),inverse=1-c;
    Mat4 result;
    result.m[0]=x*x*inverse+c;result.m[1]=x*y*inverse+z*s;result.m[2]=x*z*inverse-y*s;
    result.m[4]=y*x*inverse-z*s;result.m[5]=y*y*inverse+c;result.m[6]=y*z*inverse+x*s;
    result.m[8]=z*x*inverse+y*s;result.m[9]=z*y*inverse-x*s;result.m[10]=z*z*inverse+c;
    return result;
}
static matrix_float4x4 toSIMD(const Mat4& matrix) {
    matrix_float4x4 result;
    std::memcpy(&result,matrix.m,sizeof(result));
    return result;
}
static vector_float4 toSIMD(const Vec4& value) { return (vector_float4){value.x,value.y,value.z,value.w}; }

struct PointerState { GLint size=3;GLenum type=GL_FLOAT;GLsizei stride=0;const void* pointer=nullptr;GLuint buffer=0;bool enabled=false; };
struct TextureState {
    int width=0,height=0;
    id<MTLTexture> texture=nil;
    GLint minFilter=GL_NEAREST,magFilter=GL_NEAREST,wrapS=GL_REPEAT,wrapT=GL_REPEAT;
};
struct BufferState { std::vector<uint8_t> bytes; };
struct LightState { Vec4 position{0,0,1,0},ambient{0,0,0,1},diffuse{1,1,1,1},specular{1,1,1,1}; };
struct DisplayList { std::vector<std::function<void()>> commands; };
struct MetalVertex {
    float position[3];
    float normal[3];
    float color[4];
    float texCoord[2];
};
static_assert(sizeof(MetalVertex)==48,"MetalVertex layout must match the Metal vertex descriptor");

class Context {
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
    bool stageDiagnostics=false;
    Vec4 currentColor{1,1,1,1},currentNormal{0,0,1,0},fogColor{0,0,0,1},globalAmbient{.2f,.2f,.2f,1},clearColorValue{0,0,0,1};
    float fogStart=0,fogEnd=1,fogDensity=1,clearDepthValue=1;
    GLenum fogMode=GL_EXP;
    LightState lights[2];
    GLenum blendSrc=GL_ONE,blendDst=GL_ZERO,depthFunc=GL_LESS,cullFace=GL_BACK,frontFace=GL_CCW,alphaFunc=GL_ALWAYS;
    float alphaRef=0,depthNear=0,depthFar=1,polygonFactor=0,polygonUnits=0;
    bool depthMask=true,colorMask[4]={true,true,true,true};
    GLint viewport[4]={0,0,0,0},scissor[4]={0,0,0,0};
    std::unordered_map<GLenum,bool> caps;

    id<MTLDevice> device=nil;
    id<MTLCommandQueue> commandQueue=nil;
    id<MTLLibrary> library=nil;
    id<MTLFunction> vertexFunction=nil,fragmentFunction=nil;
    id<MTLTexture> colorTarget=nil,depthTarget=nil,whiteTexture=nil;
    id<MTLSamplerState> defaultSampler=nil;
    id<MTLCommandBuffer> commandBuffer=nil;
    id<MTLRenderCommandEncoder> encoder=nil;
    NSMutableDictionary* pipelineStates=nil;
    NSMutableDictionary* depthStates=nil;
    NSMutableDictionary* samplerStates=nil;
    NSMutableArray* frameBuffers=nil;
    id<MTLBuffer> currentBuffer=nil;
    NSUInteger currentOffset=0;

    bool initialize(int w,int h) {
        device=MTLCreateSystemDefaultDevice();
        if(!device) { NSLog(@"MCPE_METAL no system Metal device");return false; }
        commandQueue=[device newCommandQueue];
        library=[device newDefaultLibrary];
        if(!commandQueue||!library) { NSLog(@"MCPE_METAL failed to create command queue or default library");return false; }
        vertexFunction=[library newFunctionWithName:@"watchVertex"];
        fragmentFunction=[library newFunctionWithName:@"watchFragment"];
        if(!vertexFunction||!fragmentFunction) { NSLog(@"MCPE_METAL shader functions missing");return false; }
        pipelineStates=[NSMutableDictionary dictionary];
        depthStates=[NSMutableDictionary dictionary];
        samplerStates=[NSMutableDictionary dictionary];
        frameBuffers=[NSMutableArray array];
        resize(w,h);
        if(!colorTarget||!depthTarget)return false;
        uint8_t white[4]={255,255,255,255};
        MTLTextureDescriptor* descriptor=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
        descriptor.usage=MTLTextureUsageShaderRead;
        descriptor.storageMode=MTLStorageModeShared;
        whiteTexture=[device newTextureWithDescriptor:descriptor];
        [whiteTexture replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:white bytesPerRow:4];
        TextureState defaults;
        defaultSampler=samplerFor(defaults);
        NSLog(@"MCPE_METAL initialized device=%@ size=%dx%d",device.name,width,height);
        return whiteTexture!=nil&&defaultSampler!=nil;
    }

    void resize(int w,int h) {
        width=std::max(1,w);height=std::max(1,h);
        MTLTextureDescriptor* color=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:width height:height mipmapped:NO];
        color.usage=MTLTextureUsageRenderTarget;
        color.storageMode=MTLStorageModeShared;
        colorTarget=[device newTextureWithDescriptor:color];
        colorTarget.label=@"MCPE Metal color target";
        MTLTextureDescriptor* depth=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:width height:height mipmapped:NO];
        depth.usage=MTLTextureUsageRenderTarget;
        depth.storageMode=MTLStorageModePrivate;
        depthTarget=[device newTextureWithDescriptor:depth];
        depthTarget.label=@"MCPE Metal depth target";
        viewport[0]=viewport[1]=0;viewport[2]=width;viewport[3]=height;
        scissor[0]=scissor[1]=0;scissor[2]=width;scissor[3]=height;
    }

    Mat4& matrix() { return matrixMode==GL_PROJECTION?projectionStack.back():(matrixMode==GL_TEXTURE?textureStack.back():modelViewStack.back()); }
    std::vector<Mat4>& stack() { return matrixMode==GL_PROJECTION?projectionStack:(matrixMode==GL_TEXTURE?textureStack:modelViewStack); }

    void ensureCommandBuffer() { if(!commandBuffer)commandBuffer=[commandQueue commandBuffer]; }
    void endEncoder() { if(encoder){[encoder endEncoding];encoder=nil;} }
    void newEncoder(BOOL clearColor,BOOL clearDepth) {
        endEncoder();
        ensureCommandBuffer();
        MTLRenderPassDescriptor* pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture=colorTarget;
        pass.colorAttachments[0].loadAction=clearColor?MTLLoadActionClear:MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        pass.colorAttachments[0].clearColor=MTLClearColorMake(clearColorValue.x,clearColorValue.y,clearColorValue.z,clearColorValue.w);
        pass.depthAttachment.texture=depthTarget;
        pass.depthAttachment.loadAction=clearDepth?MTLLoadActionClear:MTLLoadActionLoad;
        pass.depthAttachment.storeAction=MTLStoreActionStore;
        pass.depthAttachment.clearDepth=clearDepthValue;
        encoder=[commandBuffer renderCommandEncoderWithDescriptor:pass];
        encoder.label=clearColor||clearDepth?@"MCPE Metal clear pass":@"MCPE Metal draw pass";
    }
    void ensureEncoder() { if(!encoder)newEncoder(NO,NO); }
    void clear(GLbitfield mask) {
        BOOL clearColor=(mask&GL_COLOR_BUFFER_BIT)!=0;
        BOOL clearDepth=(mask&GL_DEPTH_BUFFER_BIT)!=0;
        if(clearColor||clearDepth)newEncoder(clearColor,clearDepth);
    }
    void synchronize() {
        endEncoder();
        if(commandBuffer) {
            [commandBuffer commit];
            [commandBuffer waitUntilCompleted];
            if(commandBuffer.status==MTLCommandBufferStatusError)
                NSLog(@"MCPE_METAL command buffer error: %@",commandBuffer.error);
            commandBuffer=nil;
        }
    }
    void beginFrame() {
        synchronize();
        [frameBuffers removeAllObjects];
        currentBuffer=nil;currentOffset=0;
        invalidVertexReads=0;drawCalls=0;diagnosticFrame++;
    }

    NSUInteger allocate(NSUInteger length,NSUInteger alignment) {
        NSUInteger offset=(currentOffset+alignment-1)&~(alignment-1);
        if(!currentBuffer||offset+length>currentBuffer.length) {
            NSUInteger capacity=std::max((NSUInteger)(16*1024*1024),length+alignment);
            currentBuffer=[device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
            if(!currentBuffer)return NSNotFound;
            currentBuffer.label=@"MCPE Metal per-frame vertices and uniforms";
            [frameBuffers addObject:currentBuffer];
            currentOffset=0;offset=0;
        }
        currentOffset=offset+length;
        return offset;
    }

    MTLBlendFactor blendFactor(GLenum factor) const {
        switch(factor) {
            case GL_ZERO:return MTLBlendFactorZero;
            case GL_ONE:return MTLBlendFactorOne;
            case GL_SRC_COLOR:return MTLBlendFactorSourceColor;
            case GL_ONE_MINUS_SRC_COLOR:return MTLBlendFactorOneMinusSourceColor;
            case GL_SRC_ALPHA:return MTLBlendFactorSourceAlpha;
            case GL_ONE_MINUS_SRC_ALPHA:return MTLBlendFactorOneMinusSourceAlpha;
            case GL_DST_ALPHA:return MTLBlendFactorDestinationAlpha;
            case GL_ONE_MINUS_DST_ALPHA:return MTLBlendFactorOneMinusDestinationAlpha;
            case GL_DST_COLOR:return MTLBlendFactorDestinationColor;
            case GL_ONE_MINUS_DST_COLOR:return MTLBlendFactorOneMinusDestinationColor;
            case GL_SRC_ALPHA_SATURATE:return MTLBlendFactorSourceAlphaSaturated;
            default:return MTLBlendFactorOne;
        }
    }
    MTLCompareFunction compareFunction(GLenum function) const {
        switch(function) {
            case GL_NEVER:return MTLCompareFunctionNever;
            case GL_LESS:return MTLCompareFunctionLess;
            case GL_EQUAL:return MTLCompareFunctionEqual;
            case GL_LEQUAL:return MTLCompareFunctionLessEqual;
            case GL_GREATER:return MTLCompareFunctionGreater;
            case GL_NOTEQUAL:return MTLCompareFunctionNotEqual;
            case GL_GEQUAL:return MTLCompareFunctionGreaterEqual;
            default:return MTLCompareFunctionAlways;
        }
    }
    MTLColorWriteMask writeMask() const {
        MTLColorWriteMask mask=0;
        if(colorMask[0])mask|=MTLColorWriteMaskRed;
        if(colorMask[1])mask|=MTLColorWriteMaskGreen;
        if(colorMask[2])mask|=MTLColorWriteMaskBlue;
        if(colorMask[3])mask|=MTLColorWriteMaskAlpha;
        return mask;
    }
    id<MTLRenderPipelineState> pipelineState() {
        uint64_t key=(caps[GL_BLEND]?1:0);
        key|=(uint64_t)blendSrc<<1;key|=(uint64_t)blendDst<<13;
        key|=(uint64_t)depthFunc<<25;key|=(uint64_t)(depthMask?1:0)<<37;
        key|=(uint64_t)writeMask()<<38;
        NSNumber* number=@(key);
        id<MTLRenderPipelineState> cached=pipelineStates[number];
        if(cached)return cached;
        MTLRenderPipelineDescriptor* descriptor=[[MTLRenderPipelineDescriptor alloc]init];
        descriptor.label=@"MCPE OpenGL ES 1 compatibility pipeline";
        descriptor.vertexFunction=vertexFunction;
        descriptor.fragmentFunction=fragmentFunction;
        MTLVertexDescriptor* layout=[[MTLVertexDescriptor alloc]init];
        layout.attributes[0].format=MTLVertexFormatFloat3;layout.attributes[0].offset=offsetof(MetalVertex,position);layout.attributes[0].bufferIndex=0;
        layout.attributes[1].format=MTLVertexFormatFloat3;layout.attributes[1].offset=offsetof(MetalVertex,normal);layout.attributes[1].bufferIndex=0;
        layout.attributes[2].format=MTLVertexFormatFloat4;layout.attributes[2].offset=offsetof(MetalVertex,color);layout.attributes[2].bufferIndex=0;
        layout.attributes[3].format=MTLVertexFormatFloat2;layout.attributes[3].offset=offsetof(MetalVertex,texCoord);layout.attributes[3].bufferIndex=0;
        layout.layouts[0].stride=sizeof(MetalVertex);layout.layouts[0].stepRate=1;layout.layouts[0].stepFunction=MTLVertexStepFunctionPerVertex;
        descriptor.vertexDescriptor=layout;
        MTLRenderPipelineColorAttachmentDescriptor* attachment=descriptor.colorAttachments[0];
        attachment.pixelFormat=colorTarget.pixelFormat;
        attachment.blendingEnabled=caps[GL_BLEND];
        attachment.sourceRGBBlendFactor=blendFactor(blendSrc);attachment.destinationRGBBlendFactor=blendFactor(blendDst);
        attachment.sourceAlphaBlendFactor=blendFactor(blendSrc);attachment.destinationAlphaBlendFactor=blendFactor(blendDst);
        attachment.rgbBlendOperation=MTLBlendOperationAdd;attachment.alphaBlendOperation=MTLBlendOperationAdd;
        attachment.writeMask=writeMask();
        descriptor.depthAttachment.pixelFormat=depthTarget.pixelFormat;
        NSError* pipelineError=nil;
        id<MTLRenderPipelineState> state=[device newRenderPipelineStateWithDescriptor:descriptor error:&pipelineError];
        if(!state) { NSLog(@"MCPE_METAL pipeline creation failed: %@",pipelineError);return nil; }
        pipelineStates[number]=state;
        return state;
    }
    id<MTLDepthStencilState> depthState() {
        uint64_t key=((uint64_t)depthFunc<<1)|(depthMask?1:0);
        NSNumber* number=@(key);
        id<MTLDepthStencilState> cached=depthStates[number];
        if(cached)return cached;
        MTLDepthStencilDescriptor* descriptor=[[MTLDepthStencilDescriptor alloc]init];
        descriptor.depthCompareFunction=compareFunction(depthFunc);
        descriptor.depthWriteEnabled=depthMask;
        id<MTLDepthStencilState> state=[device newDepthStencilStateWithDescriptor:descriptor];
        if(state)depthStates[number]=state;
        return state;
    }
    id<MTLSamplerState> samplerFor(const TextureState& texture) {
        uint64_t key=((uint64_t)texture.minFilter)|((uint64_t)texture.magFilter<<16)|((uint64_t)texture.wrapS<<32)|((uint64_t)texture.wrapT<<48);
        NSNumber* number=@(key);
        id<MTLSamplerState> cached=samplerStates[number];
        if(cached)return cached;
        MTLSamplerDescriptor* descriptor=[[MTLSamplerDescriptor alloc]init];
        BOOL linearMin=texture.minFilter==GL_LINEAR||texture.minFilter==GL_LINEAR_MIPMAP_NEAREST||texture.minFilter==GL_LINEAR_MIPMAP_LINEAR;
        descriptor.minFilter=linearMin?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
        descriptor.magFilter=texture.magFilter==GL_LINEAR?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
        descriptor.mipFilter=MTLSamplerMipFilterNotMipmapped;
        descriptor.sAddressMode=texture.wrapS==GL_CLAMP_TO_EDGE?MTLSamplerAddressModeClampToEdge:MTLSamplerAddressModeRepeat;
        descriptor.tAddressMode=texture.wrapT==GL_CLAMP_TO_EDGE?MTLSamplerAddressModeClampToEdge:MTLSamplerAddressModeRepeat;
        id<MTLSamplerState> state=[device newSamplerStateWithDescriptor:descriptor];
        if(state)samplerStates[number]=state;
        return state;
    }

    MetalVertex vertexAt(GLint index) {
        MetalVertex result{};
        result.normal[0]=currentNormal.x;result.normal[1]=currentNormal.y;result.normal[2]=currentNormal.z;
        result.color[0]=currentColor.x;result.color[1]=currentColor.y;result.color[2]=currentColor.z;result.color[3]=currentColor.w;
        auto read=[&](const PointerState& state,GLint item,int components,float* output,bool normalized) {
            const uint8_t* bytes=bytesFor(state,item,components*componentSize(state.type));
            int componentBytes=componentSize(state.type);
            for(int componentIndex=0;componentIndex<components;componentIndex++)
                output[componentIndex]=component(bytes?bytes+componentIndex*componentBytes:nullptr,state.type,normalized);
        };
        read(vertex,index,3,result.position,false);
        if(texCoord.enabled)read(texCoord,index,2,result.texCoord,false);
        if(normal.enabled)read(normal,index,3,result.normal,false);
        if(color.enabled) {
            float values[4]={1,1,1,1};
            read(color,index,std::min(4,color.size),values,true);
            std::memcpy(result.color,values,sizeof(values));
        }
        return result;
    }

    void applyViewportAndScissor() {
        MTLViewport metalViewport{(double)viewport[0],(double)(height-viewport[1]-viewport[3]),
            (double)viewport[2],(double)viewport[3],(double)depthNear,(double)depthFar};
        [encoder setViewport:metalViewport];
        if(caps[GL_SCISSOR_TEST]) {
            int left=std::max(0,scissor[0]);
            int top=std::max(0,height-scissor[1]-scissor[3]);
            int right=std::min(width,scissor[0]+scissor[2]);
            int bottom=std::min(height,height-scissor[1]);
            if(right<=left||bottom<=top) {
                MTLScissorRect empty{0,0,0,0};[encoder setScissorRect:empty];
            } else {
                MTLScissorRect rect{(NSUInteger)left,(NSUInteger)top,(NSUInteger)(right-left),(NSUInteger)(bottom-top)};
                [encoder setScissorRect:rect];
            }
        } else {
            MTLScissorRect full{0,0,(NSUInteger)width,(NSUInteger)height};[encoder setScissorRect:full];
        }
    }

    void draw(GLenum mode,GLint first,GLsizei count) {
        if(count<=0||!vertex.pointer&&!vertex.buffer)return;
        std::vector<MetalVertex> source;
        source.reserve(count);
        for(int index=0;index<count;index++)source.push_back(vertexAt(first+index));
        std::vector<MetalVertex> vertices;
        MTLPrimitiveType primitive=MTLPrimitiveTypeTriangle;
        if(mode==GL_TRIANGLES||mode==GL_TRIANGLE_STRIP) {
            vertices=std::move(source);primitive=mode==GL_TRIANGLES?MTLPrimitiveTypeTriangle:MTLPrimitiveTypeTriangleStrip;
        } else if(mode==GL_LINES||mode==GL_LINE_STRIP||mode==GL_POINTS) {
            vertices=std::move(source);primitive=mode==GL_LINES?MTLPrimitiveTypeLine:(mode==GL_LINE_STRIP?MTLPrimitiveTypeLineStrip:MTLPrimitiveTypePoint);
        } else if(mode==GL_QUADS) {
            for(int index=0;index+3<count;index+=4) {
                vertices.push_back(source[index]);vertices.push_back(source[index+1]);vertices.push_back(source[index+2]);
                vertices.push_back(source[index]);vertices.push_back(source[index+2]);vertices.push_back(source[index+3]);
            }
        } else if(mode==GL_TRIANGLE_FAN) {
            for(int index=1;index+1<count;index++) {
                vertices.push_back(source[0]);vertices.push_back(source[index]);vertices.push_back(source[index+1]);
            }
        } else if(mode==GL_LINE_LOOP) {
            primitive=MTLPrimitiveTypeLine;
            for(int index=0;index<count;index++) {
                vertices.push_back(source[index]);vertices.push_back(source[(index+1)%count]);
            }
        } else return;
        if(vertices.empty())return;
        if(caps[GL_CULL_FACE]&&cullFace==GL_FRONT_AND_BACK)return;
        ensureEncoder();
        id<MTLRenderPipelineState> pipeline=pipelineState();
        id<MTLDepthStencilState> depth=depthState();
        if(!pipeline||!depth)return;
        auto textureIterator=textures.find(boundTexture);
        bool hasTexture=caps[GL_TEXTURE_2D]&&textureIterator!=textures.end()&&textureIterator->second.texture!=nil;
        WatchMetalUniforms uniforms{};
        uniforms.projectionMatrix=toSIMD(projectionStack.back());
        uniforms.modelViewMatrix=toSIMD(modelViewStack.back());
        uniforms.textureMatrix=toSIMD(textureStack.back());
        uniforms.globalAmbient=toSIMD(globalAmbient);uniforms.fogColor=toSIMD(fogColor);
        for(int index=0;index<2;index++) {
            uniforms.lightPosition[index]=toSIMD(lights[index].position);
            uniforms.lightAmbient[index]=toSIMD(lights[index].ambient);
            uniforms.lightDiffuse[index]=toSIMD(lights[index].diffuse);
            uniforms.lightEnabled[index]=caps[GL_LIGHT0+index]?1:0;
        }
        uniforms.fogStart=fogStart;uniforms.fogEnd=fogEnd;uniforms.fogDensity=fogDensity;uniforms.alphaRef=alphaRef;
        uniforms.fogMode=fogMode;uniforms.lightingEnabled=caps[GL_LIGHTING]?1:0;
        uniforms.fogEnabled=caps[GL_FOG]?1:0;uniforms.alphaFunc=alphaFunc;
        uniforms.alphaTestEnabled=caps[GL_ALPHA_TEST]?1:0;uniforms.textureEnabled=hasTexture?1:0;
        NSUInteger uniformOffset=allocate(sizeof(uniforms),256);
        if(uniformOffset==NSNotFound)return;
        id<MTLBuffer> uniformBuffer=currentBuffer;
        std::memcpy((uint8_t*)uniformBuffer.contents+uniformOffset,&uniforms,sizeof(uniforms));
        NSUInteger vertexBytes=vertices.size()*sizeof(MetalVertex);
        NSUInteger vertexOffset=allocate(vertexBytes,16);
        if(vertexOffset==NSNotFound)return;
        id<MTLBuffer> vertexBuffer=currentBuffer;
        std::memcpy((uint8_t*)vertexBuffer.contents+vertexOffset,vertices.data(),vertexBytes);
        [encoder setRenderPipelineState:pipeline];[encoder setDepthStencilState:depth];
        applyViewportAndScissor();
        if(!caps[GL_CULL_FACE])[encoder setCullMode:MTLCullModeNone];
        else [encoder setCullMode:cullFace==GL_FRONT?MTLCullModeFront:MTLCullModeBack];
        [encoder setFrontFacingWinding:frontFace==GL_CCW?MTLWindingCounterClockwise:MTLWindingClockwise];
        float offsetFactor=(caps[GL_POLYGON_OFFSET_FILL]||caps[GL_POLYGON_OFFSET_LINE])?polygonFactor:0;
        float offsetUnits=(caps[GL_POLYGON_OFFSET_FILL]||caps[GL_POLYGON_OFFSET_LINE])?polygonUnits:0;
        [encoder setDepthBias:offsetUnits*0.00001f clamp:0 slopeScale:offsetFactor];
        [encoder setVertexBuffer:vertexBuffer offset:vertexOffset atIndex:0];
        [encoder setVertexBuffer:uniformBuffer offset:uniformOffset atIndex:1];
        [encoder setFragmentBuffer:uniformBuffer offset:uniformOffset atIndex:0];
        [encoder setFragmentTexture:hasTexture?textureIterator->second.texture:whiteTexture atIndex:0];
        [encoder setFragmentSamplerState:hasTexture?samplerFor(textureIterator->second):defaultSampler atIndex:0];
        [encoder drawPrimitives:primitive vertexStart:0 vertexCount:vertices.size()];
        drawCalls++;
    }

    void upload(TextureState& texture,int x,int y,int w,int h,GLenum format,GLenum type,const void* pixels,bool allocateTexture) {
        if(w<0||h<0||x<0||y<0||(!allocateTexture&&(x+w>texture.width||y+h>texture.height))) { error=GL_INVALID_VALUE;return; }
        if(allocateTexture||!texture.texture||texture.width!=w||texture.height!=h) {
            if(allocateTexture) { texture.width=w;texture.height=h; }
            MTLTextureDescriptor* descriptor=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:std::max(1,texture.width) height:std::max(1,texture.height) mipmapped:NO];
            descriptor.usage=MTLTextureUsageShaderRead;
            descriptor.storageMode=MTLStorageModeShared;
            texture.texture=[device newTextureWithDescriptor:descriptor];
            texture.texture.label=[NSString stringWithFormat:@"MCPE GL texture %u",boundTexture];
        }
        if(!texture.texture||w==0||h==0)return;
        auto rgba=rgbaPixels(w,h,format,type,pixels);
        [texture.texture replaceRegion:MTLRegionMake2D(x,y,w,h) mipmapLevel:0 withBytes:rgba.data() bytesPerRow:(NSUInteger)w*4];
    }

    int endFrame(uint8_t* pixels,int byteCount) {
        if(!pixels||byteCount<width*height*4||!colorTarget)return 0;
        synchronize();
        [colorTarget getBytes:pixels bytesPerRow:(NSUInteger)width*4 fromRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0];
        for(int index=3;index<width*height*4;index+=4)pixels[index]=255;
        if(stageDiagnostics&&(diagnosticFrame<3||diagnosticFrame%60==0))
            NSLog(@"MCPE_METAL frame=%llu drawCalls=%llu",(unsigned long long)diagnosticFrame,(unsigned long long)drawCalls);
        return 1;
    }

    static int componentSize(GLenum type) { return (type==GL_BYTE||type==GL_UNSIGNED_BYTE)?1:((type==GL_SHORT||type==GL_UNSIGNED_SHORT)?2:4); }
    static float component(const uint8_t* pointer,GLenum type,bool normalized) {
        if(!pointer)return 0;
        if(type==GL_FLOAT){float value;std::memcpy(&value,pointer,4);return value;}
        if(type==GL_BYTE){int8_t value;std::memcpy(&value,pointer,1);return normalized?std::max(-1.f,value/127.f):(float)value;}
        if(type==GL_UNSIGNED_BYTE)return normalized?*pointer/255.f:(float)*pointer;
        if(type==GL_SHORT){int16_t value;std::memcpy(&value,pointer,2);return normalized?std::max(-1.f,value/32767.f):(float)value;}
        if(type==GL_UNSIGNED_SHORT){uint16_t value;std::memcpy(&value,pointer,2);return normalized?value/65535.f:(float)value;}
        if(type==GL_FIXED){int32_t value;std::memcpy(&value,pointer,4);return value/65536.f;}
        return 0;
    }
    const uint8_t* bytesFor(const PointerState& state,GLint index,GLsizei dataSize) {
        GLsizei stride=state.stride?state.stride:dataSize;
        size_t offset=(size_t)(intptr_t)state.pointer+(size_t)index*stride;
        if(state.buffer) {
            auto iterator=buffers.find(state.buffer);
            if(iterator==buffers.end()||offset+(size_t)dataSize>iterator->second.bytes.size()) { invalidVertexReads++;return nullptr; }
            return iterator->second.bytes.data()+offset;
        }
        if(!state.pointer)return nullptr;
        return (const uint8_t*)state.pointer+(size_t)index*stride;
    }
    static std::vector<uint8_t> rgbaPixels(GLsizei w,GLsizei h,GLenum format,GLenum type,const void* data) {
        std::vector<uint8_t> output((size_t)std::max(0,w)*std::max(0,h)*4,255);
        if(!data||w<=0||h<=0)return output;
        int channels=format==GL_RGBA?4:(format==GL_RGB?3:(format==GL_LUMINANCE_ALPHA?2:1));
        for(size_t index=0;index<(size_t)w*h;index++) {
            uint8_t* destination=&output[index*4];
            if(type==GL_UNSIGNED_SHORT_5_6_5) {
                uint16_t value;std::memcpy(&value,(const uint8_t*)data+index*2,2);
                destination[0]=((value>>11)&31)*255/31;destination[1]=((value>>5)&63)*255/63;destination[2]=(value&31)*255/31;continue;
            }
            if(type==GL_UNSIGNED_SHORT_4_4_4_4) {
                uint16_t value;std::memcpy(&value,(const uint8_t*)data+index*2,2);
                destination[0]=((value>>12)&15)*17;destination[1]=((value>>8)&15)*17;destination[2]=((value>>4)&15)*17;destination[3]=(value&15)*17;continue;
            }
            if(type==GL_UNSIGNED_SHORT_5_5_5_1) {
                uint16_t value;std::memcpy(&value,(const uint8_t*)data+index*2,2);
                destination[0]=((value>>11)&31)*255/31;destination[1]=((value>>6)&31)*255/31;destination[2]=((value>>1)&31)*255/31;destination[3]=(value&1)?255:0;continue;
            }
            const uint8_t* source=(const uint8_t*)data+index*channels;
            if(format==GL_LUMINANCE){destination[0]=destination[1]=destination[2]=source[0];destination[3]=255;}
            else if(format==GL_LUMINANCE_ALPHA){destination[0]=destination[1]=destination[2]=source[0];destination[3]=source[1];}
            else if(format==GL_ALPHA){destination[0]=destination[1]=destination[2]=255;destination[3]=source[0];}
            else {for(int channel=0;channel<channels;channel++)destination[channel]=source[channel];if(channels==3)destination[3]=255;}
        }
        return output;
    }
};

static Context* g=nullptr;
static bool record(const std::function<void()>& function) {
    if(!g||!g->recordingList||g->replaying)return false;
    g->lists[g->recordingList].commands.push_back(function);return true;
}
static void setError(GLenum value) { if(g&&g->error==GL_NO_ERROR)g->error=value; }
static void replay(GLuint id) {
    if(!g)return;
    auto iterator=g->lists.find(id);if(iterator==g->lists.end())return;
    bool previous=g->replaying;g->replaying=true;auto commands=iterator->second.commands;
    for(auto& command:commands)command();
    g->replaying=previous;
}
}

extern "C" {
int WatchGLCreateContext(int w,int h) {
    if(g){g->synchronize();delete g;g=nullptr;}
    g=new Context();
    if(!g->initialize(w,h)){delete g;g=nullptr;return 0;}
    return 1;
}
void WatchGLResize(int w,int h){if(g){g->synchronize();g->resize(w,h);}}
void WatchGLBeginFrame(void){if(g)g->beginFrame();}
int WatchGLEndFrame(uint8_t* pixels,int byteCount){return g?g->endFrame(pixels,byteCount):0;}
void WatchGLDestroyContext(void){if(g){g->synchronize();delete g;g=nullptr;}}
int WatchGLWidth(void){return g?g->width:0;}
int WatchGLHeight(void){return g?g->height:0;}
uint64_t WatchGLInvalidVertexReads(void){return g?g->invalidVertexReads:0;}
void WatchGLSetStageDiagnostics(int enabled){if(g)g->stageDiagnostics=enabled!=0;}
void WatchGLStage(const char* stage){if(g&&g->stageDiagnostics)NSLog(@"MCPE_STAGE_METAL frame=%llu stage=%s drawCalls=%llu",(unsigned long long)g->diagnosticFrame,stage?stage:"unknown",(unsigned long long)g->drawCalls);}
void glAlphaFunc(GLenum function,GLfloat reference){if(record([=]{glAlphaFunc(function,reference);}))return;if(g){g->alphaFunc=function;g->alphaRef=reference;}}
void glBindBuffer(GLenum target,GLuint buffer){if(record([=]{glBindBuffer(target,buffer);}))return;if(g&&target==GL_ARRAY_BUFFER)g->boundBuffer=buffer;}
void glBindTexture(GLenum target,GLuint texture){if(record([=]{glBindTexture(target,texture);}))return;if(g&&target==GL_TEXTURE_2D)g->boundTexture=texture;}
void glBlendFunc(GLenum source,GLenum destination){if(record([=]{glBlendFunc(source,destination);}))return;if(g){g->blendSrc=source;g->blendDst=destination;}}
void glBufferData(GLenum target,GLsizeiptr size,const void* data,GLenum){if(!g||target!=GL_ARRAY_BUFFER||size<0){setError(GL_INVALID_VALUE);return;}auto& buffer=g->buffers[g->boundBuffer];buffer.bytes.resize(size);if(data&&size)std::memcpy(buffer.bytes.data(),data,size);}
void glBufferSubData(GLenum target,GLintptr offset,GLsizeiptr size,const void* data){if(!g||target!=GL_ARRAY_BUFFER)return;auto& bytes=g->buffers[g->boundBuffer].bytes;if(offset<0||size<0||offset+size>(GLintptr)bytes.size()){setError(GL_INVALID_VALUE);return;}if(data)std::memcpy(bytes.data()+offset,data,size);}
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
void glFinish(void){if(g)g->synchronize();}
void glFlush(void){if(g)g->synchronize();}
void glFogf(GLenum parameter,GLfloat value){if(record([=]{glFogf(parameter,value);}))return;if(!g)return;if(parameter==GL_FOG_START)g->fogStart=value;else if(parameter==GL_FOG_END)g->fogEnd=value;else if(parameter==GL_FOG_DENSITY)g->fogDensity=value;else if(parameter==GL_FOG_MODE)g->fogMode=(GLenum)value;}
void glFogfv(GLenum parameter,const GLfloat* values){if(parameter==GL_FOG_COLOR){Vec4 color{values[0],values[1],values[2],values[3]};if(record([=]{float copy[4]={color.x,color.y,color.z,color.w};glFogfv(parameter,copy);}))return;if(g)g->fogColor=color;}else glFogf(parameter,*values);}
void glFogi(GLenum parameter,GLint value){glFogf(parameter,(GLfloat)value);}
void glFogx(GLenum parameter,GLfixed value){glFogf(parameter,parameter==GL_FOG_MODE?(GLfloat)value:value/65536.f);}
void glFrontFace(GLenum mode){if(record([=]{glFrontFace(mode);}))return;if(g)g->frontFace=mode;}
void glGenBuffers(GLsizei count,GLuint* ids){if(g)for(int index=0;index<count;index++){ids[index]=g->nextBuffer++;g->buffers[ids[index]]={};}}
GLuint glGenLists(GLsizei count){if(!g||count<=0)return 0;GLuint id=g->nextList;g->nextList+=count;return id;}
void glGenTextures(GLsizei count,GLuint* ids){if(g)for(int index=0;index<count;index++){ids[index]=g->nextTexture++;g->textures[ids[index]]=TextureState{};}}
GLenum glGetError(void){if(!g)return GL_NO_ERROR;GLenum value=g->error;g->error=GL_NO_ERROR;return value;}
void glGetFloatv(GLenum parameter,GLfloat* destination){if(!g)return;if(parameter==GL_MODELVIEW_MATRIX)std::memcpy(destination,g->modelViewStack.back().m,64);else if(parameter==GL_PROJECTION_MATRIX)std::memcpy(destination,g->projectionStack.back().m,64);else if(parameter==GL_TEXTURE_MATRIX)std::memcpy(destination,g->textureStack.back().m,64);else if(parameter==GL_CURRENT_COLOR){destination[0]=g->currentColor.x;destination[1]=g->currentColor.y;destination[2]=g->currentColor.z;destination[3]=g->currentColor.w;}else if(parameter==GL_FOG_COLOR){destination[0]=g->fogColor.x;destination[1]=g->fogColor.y;destination[2]=g->fogColor.z;destination[3]=g->fogColor.w;}}
void glGetIntegerv(GLenum parameter,GLint* destination){if(!g)return;if(parameter==GL_VIEWPORT)for(int index=0;index<4;index++)destination[index]=g->viewport[index];else if(parameter==GL_SCISSOR_BOX)for(int index=0;index<4;index++)destination[index]=g->scissor[index];else if(parameter==GL_TEXTURE_BINDING_2D)*destination=g->boundTexture;else if(parameter==GL_MAX_TEXTURE_SIZE)*destination=4096;else if(parameter==GL_MAX_LIGHTS)*destination=2;}
const GLubyte* glGetString(GLenum name){if(name==GL_VENDOR)return(const GLubyte*)"Apple";if(name==GL_RENDERER)return(const GLubyte*)"Apple Watch Metal renderer";if(name==GL_VERSION)return(const GLubyte*)"OpenGL ES-CM 1.1 Metal compatibility";return(const GLubyte*)"";}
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
void glReadPixels(GLint x,GLint y,GLsizei w,GLsizei h,GLenum format,GLenum type,void* pointer){if(!g||format!=GL_RGBA||type!=GL_UNSIGNED_BYTE){setError(GL_INVALID_OPERATION);return;}g->synchronize();for(int row=0;row<h;row++){int sourceY=g->height-y-h+row;if(sourceY<0||sourceY>=g->height)continue;int sourceX=std::max(0,x);int copyWidth=std::min(w,g->width-sourceX);if(copyWidth<=0)continue;uint8_t* destination=(uint8_t*)pointer+(size_t)row*w*4;[g->colorTarget getBytes:destination bytesPerRow:(NSUInteger)copyWidth*4 fromRegion:MTLRegionMake2D(sourceX,sourceY,copyWidth,1) mipmapLevel:0];}}
void glRotatef(GLfloat angle,GLfloat x,GLfloat y,GLfloat z){if(record([=]{glRotatef(angle,x,y,z);}))return;if(g)g->matrix()=g->matrix()*rotation(angle,x,y,z);}
void glScalef(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glScalef(x,y,z);}))return;if(g)g->matrix()=g->matrix()*scale(x,y,z);}
void glScissor(GLint x,GLint y,GLsizei w,GLsizei h){if(record([=]{glScissor(x,y,w,h);}))return;if(g){g->scissor[0]=x;g->scissor[1]=y;g->scissor[2]=w;g->scissor[3]=h;}}
void glShadeModel(GLenum){}
void glTexCoordPointer(GLint size,GLenum type,GLsizei stride,const void* pointer){if(record([=]{glTexCoordPointer(size,type,stride,pointer);}))return;if(g)g->texCoord={size,type,stride,pointer,g->boundBuffer,g->texCoord.enabled};}
void glTexImage2D(GLenum target,GLint level,GLenum internal,GLsizei w,GLsizei h,GLint border,GLenum format,GLenum type,const void* pixels){if(record([=]{glTexImage2D(target,level,internal,w,h,border,format,type,pixels);}))return;if(!g||target!=GL_TEXTURE_2D||level!=0||border!=0){setError(GL_INVALID_VALUE);return;}g->synchronize();g->upload(g->textures[g->boundTexture],0,0,w,h,format,type,pixels,true);}
void glTexParameteri(GLenum target,GLenum parameter,GLint value){if(record([=]{glTexParameteri(target,parameter,value);}))return;if(!g||target!=GL_TEXTURE_2D)return;auto& texture=g->textures[g->boundTexture];if(parameter==GL_TEXTURE_MIN_FILTER)texture.minFilter=value;else if(parameter==GL_TEXTURE_MAG_FILTER)texture.magFilter=value;else if(parameter==GL_TEXTURE_WRAP_S)texture.wrapS=value;else if(parameter==GL_TEXTURE_WRAP_T)texture.wrapT=value;}
void glTexSubImage2D(GLenum target,GLint level,GLint x,GLint y,GLsizei w,GLsizei h,GLenum format,GLenum type,const void* pixels){if(record([=]{glTexSubImage2D(target,level,x,y,w,h,format,type,pixels);}))return;if(!g||target!=GL_TEXTURE_2D||level!=0){setError(GL_INVALID_VALUE);return;}g->synchronize();auto iterator=g->textures.find(g->boundTexture);if(iterator!=g->textures.end())g->upload(iterator->second,x,y,w,h,format,type,pixels,false);}
void glTranslatef(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glTranslatef(x,y,z);}))return;if(g)g->matrix()=g->matrix()*translation(x,y,z);}
void glVertexPointer(GLint size,GLenum type,GLsizei stride,const void* pointer){if(record([=]{glVertexPointer(size,type,stride,pointer);}))return;if(g)g->vertex={size,type,stride,pointer,g->boundBuffer,g->vertex.enabled};}
void glViewport(GLint x,GLint y,GLsizei w,GLsizei h){if(record([=]{glViewport(x,y,w,h);}))return;if(g){g->viewport[0]=x;g->viewport[1]=y;g->viewport[2]=w;g->viewport[3]=h;}}
}
