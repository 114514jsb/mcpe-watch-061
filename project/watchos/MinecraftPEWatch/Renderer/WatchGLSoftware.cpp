#include "WatchGLRenderer.h"
#include <GLES/gl.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <map>
#include <set>
#include <unordered_map>
#include <vector>

namespace {
static float clampf(float v,float a,float b){return std::max(a,std::min(b,v));}
struct Vec4{float x=0,y=0,z=0,w=1;};
struct Mat4{float m[16]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};};
static Vec4 operator*(const Mat4& m,const Vec4& v){return{m.m[0]*v.x+m.m[4]*v.y+m.m[8]*v.z+m.m[12]*v.w,m.m[1]*v.x+m.m[5]*v.y+m.m[9]*v.z+m.m[13]*v.w,m.m[2]*v.x+m.m[6]*v.y+m.m[10]*v.z+m.m[14]*v.w,m.m[3]*v.x+m.m[7]*v.y+m.m[11]*v.z+m.m[15]*v.w};}
static Mat4 operator*(const Mat4&a,const Mat4&b){Mat4 r;for(int c=0;c<4;c++)for(int y=0;y<4;y++){float v=0;for(int k=0;k<4;k++)v+=a.m[k*4+y]*b.m[c*4+k];r.m[c*4+y]=v;}return r;}
static Mat4 fromGL(const GLfloat* v){Mat4 r;std::memcpy(r.m,v,64);return r;}
static Mat4 translation(float x,float y,float z){Mat4 r;r.m[12]=x;r.m[13]=y;r.m[14]=z;return r;}
static Mat4 scale(float x,float y,float z){Mat4 r;r.m[0]=x;r.m[5]=y;r.m[10]=z;return r;}
static Mat4 rotation(float angle,float x,float y,float z){float l=std::sqrt(x*x+y*y+z*z);if(!l)return{};x/=l;y/=l;z/=l;float a=angle*3.14159265358979323846f/180,c=std::cos(a),s=std::sin(a),i=1-c;Mat4 r;r.m[0]=x*x*i+c;r.m[1]=x*y*i+z*s;r.m[2]=x*z*i-y*s;r.m[4]=y*x*i-z*s;r.m[5]=y*y*i+c;r.m[6]=y*z*i+x*s;r.m[8]=z*x*i+y*s;r.m[9]=z*y*i-x*s;r.m[10]=z*z*i+c;return r;}
static Vec4 normalized3(Vec4 v){float l=std::sqrt(v.x*v.x+v.y*v.y+v.z*v.z);if(l){v.x/=l;v.y/=l;v.z/=l;}v.w=0;return v;}
static Vec4 operator+(const Vec4&a,const Vec4&b){return{a.x+b.x,a.y+b.y,a.z+b.z,a.w+b.w};}
static Vec4 operator*(const Vec4&a,const Vec4&b){return{a.x*b.x,a.y*b.y,a.z*b.z,a.w*b.w};}
static Vec4 operator*(const Vec4&a,float b){return{a.x*b,a.y*b,a.z*b,a.w*b};}
static Vec4 mix(const Vec4&a,const Vec4&b,float t){return a*(1-t)+b*t;}

struct PointerState{GLint size=3;GLenum type=GL_FLOAT;GLsizei stride=0;const void* pointer=nullptr;GLuint buffer=0;bool enabled=false;};
struct TextureState{int width=0,height=0;std::vector<uint8_t> pixels;GLint minFilter=GL_NEAREST,magFilter=GL_NEAREST,wrapS=GL_REPEAT,wrapT=GL_REPEAT;uint64_t checksum=0;};
struct BufferState{std::vector<uint8_t> bytes;};
struct LightState{Vec4 position{0,0,1,0},ambient{0,0,0,1},diffuse{1,1,1,1},specular{1,1,1,1};};
struct DisplayList{std::vector<std::function<void()>> commands;};
struct Varyings{Vec4 clip,color;float u=0,v=0,viewDepth=0;};
static Varyings mix(const Varyings&a,const Varyings&b,float t){return{mix(a.clip,b.clip,t),mix(a.color,b.color,t),a.u+(b.u-a.u)*t,a.v+(b.v-a.v)*t,a.viewDepth+(b.viewDepth-a.viewDepth)*t};}
struct Projected{float x,y,z,invW,u,v,viewDepth;Vec4 color;};
static Projected mix(const Projected&a,const Projected&b,float t){return{a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,a.z+(b.z-a.z)*t,a.invW+(b.invW-a.invW)*t,a.u+(b.u-a.u)*t,a.v+(b.v-a.v)*t,a.viewDepth+(b.viewDepth-a.viewDepth)*t,mix(a.color,b.color,t)};}

class Context{
public:
 int width=0,height=0;std::vector<uint8_t> framebuffer;std::vector<float> depth;
 GLenum matrixMode=GL_MODELVIEW;std::vector<Mat4> modelViewStack{Mat4{}},projectionStack{Mat4{}},textureStack{Mat4{}};
 PointerState vertex,texCoord{2,GL_FLOAT,0,nullptr,0,false},color{4,GL_UNSIGNED_BYTE,0,nullptr,0,false},normal;
 std::unordered_map<GLuint,BufferState> buffers;std::unordered_map<GLuint,TextureState> textures;std::map<GLuint,DisplayList> lists;std::set<GLuint> diagnosticTextures;
 GLuint recordingList=0;bool replaying=false;GLenum error=GL_NO_ERROR;GLuint nextBuffer=1,nextTexture=1,nextList=1,boundBuffer=0,boundTexture=0;uint64_t invalidVertexReads=0,diagnosticFrame=0;bool stageDiagnostics=false,stageActive=false;
 Vec4 currentColor{1,1,1,1},currentNormal{0,0,1,0},fogColor{0,0,0,1},globalAmbient{.2f,.2f,.2f,1},clearColorValue{0,0,0,1};float fogStart=0,fogEnd=1,fogDensity=1,clearDepthValue=1;GLenum fogMode=GL_EXP;LightState lights[2];
 GLenum blendSrc=GL_ONE,blendDst=GL_ZERO,depthFunc=GL_LESS,cullFace=GL_BACK,frontFace=GL_CCW,alphaFunc=GL_ALWAYS;float alphaRef=0,depthNear=0,depthFar=1,polygonFactor=0,polygonUnits=0;
 bool depthMask=true,colorMask[4]={true,true,true,true};GLint viewport[4]={0,0,0,0},scissor[4]={0,0,0,0};std::unordered_map<GLenum,bool> caps;
 bool initialize(int w,int h){resize(w,h);return true;}
 void resize(int w,int h){width=std::max(1,w);height=std::max(1,h);framebuffer.assign((size_t)width*height*4,0);depth.assign((size_t)width*height,1);for(size_t i=3;i<framebuffer.size();i+=4)framebuffer[i]=255;viewport[0]=viewport[1]=0;viewport[2]=width;viewport[3]=height;scissor[0]=scissor[1]=0;scissor[2]=width;scissor[3]=height;}
 Mat4& matrix(){return matrixMode==GL_PROJECTION?projectionStack.back():(matrixMode==GL_TEXTURE?textureStack.back():modelViewStack.back());}
 std::vector<Mat4>& stack(){return matrixMode==GL_PROJECTION?projectionStack:(matrixMode==GL_TEXTURE?textureStack:modelViewStack);}
 void beginFrame(){invalidVertexReads=0;diagnosticFrame++;stageActive=stageDiagnostics&&diagnosticFrame==60;diagnosticTextures.clear();}
 void stage(const char* name){if(!stageActive)return;size_t black=0,nearBlack=0;uint64_t checksum=0;for(size_t i=0;i<framebuffer.size();i+=4){unsigned int r=framebuffer[i],gr=framebuffer[i+1],b=framebuffer[i+2],m=std::max(r,std::max(gr,b));if(m==0)black++;if(m<10)nearBlack++;checksum=checksum*131+r*3+gr*5+b*7;}std::fprintf(stderr,"MCPE_STAGE frame=%llu stage=%s black=%zu nearBlack=%zu checksum=%llu texture=%u depthTest=%d depthMask=%d blend=%d alphaTest=%d\n",(unsigned long long)diagnosticFrame,name,black,nearBlack,(unsigned long long)checksum,boundTexture,caps[GL_DEPTH_TEST]?1:0,depthMask?1:0,caps[GL_BLEND]?1:0,caps[GL_ALPHA_TEST]?1:0);}
 int endFrame(uint8_t* p,int n){if(!p||n<(int)framebuffer.size())return 0;std::memcpy(p,framebuffer.data(),framebuffer.size());for(size_t i=3;i<framebuffer.size();i+=4)p[i]=255;return 1;}
};
static Context* g=nullptr;
static bool record(const std::function<void()>&fn){if(!g||!g->recordingList||g->replaying)return false;g->lists[g->recordingList].commands.push_back(fn);return true;}
static void setError(GLenum e){if(g&&g->error==GL_NO_ERROR)g->error=e;}
static int componentSize(GLenum t){return(t==GL_BYTE||t==GL_UNSIGNED_BYTE)?1:((t==GL_SHORT||t==GL_UNSIGNED_SHORT)?2:4);}
static float component(const uint8_t*p,GLenum t,bool norm){if(!p)return 0;if(t==GL_FLOAT){float v;std::memcpy(&v,p,4);return v;}if(t==GL_BYTE){int8_t v;std::memcpy(&v,p,1);return norm?std::max(-1.f,v/127.f):(float)v;}if(t==GL_UNSIGNED_BYTE)return norm?*p/255.f:(float)*p;if(t==GL_SHORT){int16_t v;std::memcpy(&v,p,2);return norm?std::max(-1.f,v/32767.f):(float)v;}if(t==GL_UNSIGNED_SHORT){uint16_t v;std::memcpy(&v,p,2);return norm?v/65535.f:(float)v;}if(t==GL_FIXED){int32_t v;std::memcpy(&v,p,4);return v/65536.f;}return 0;}
static const uint8_t* bytesFor(const PointerState&p,GLint i,GLsizei ds){GLsizei st=p.stride?p.stride:ds;size_t off=(size_t)(intptr_t)p.pointer+(size_t)i*st;if(p.buffer){auto it=g->buffers.find(p.buffer);if(it==g->buffers.end()||off+(size_t)ds>it->second.bytes.size()){g->invalidVertexReads++;return nullptr;}return it->second.bytes.data()+off;}if(!p.pointer)return nullptr;return(const uint8_t*)p.pointer+(size_t)i*st;}
static Varyings vertexAt(GLint i){
 Vec4 pos{0,0,0,1},normal=g->currentNormal,color{1,1,1,1};float uv[2]={0,0};auto p=bytesFor(g->vertex,i,3*componentSize(g->vertex.type));int size=componentSize(g->vertex.type);
 pos.x=component(p,g->vertex.type,false);pos.y=component(p?p+size:nullptr,g->vertex.type,false);pos.z=component(p?p+2*size:nullptr,g->vertex.type,false);
 if(g->texCoord.enabled){p=bytesFor(g->texCoord,i,g->texCoord.size*componentSize(g->texCoord.type));for(int k=0;k<std::min(2,g->texCoord.size);k++)uv[k]=component(p?p+k*componentSize(g->texCoord.type):nullptr,g->texCoord.type,false);}
 if(g->color.enabled){p=bytesFor(g->color,i,g->color.size*componentSize(g->color.type));float values[4]={1,1,1,1};for(int k=0;k<std::min(4,g->color.size);k++)values[k]=component(p?p+k*componentSize(g->color.type):nullptr,g->color.type,true);color={values[0],values[1],values[2],values[3]};}
 if(g->normal.enabled){p=bytesFor(g->normal,i,3*componentSize(g->normal.type));float values[3]={0,0,1};for(int k=0;k<3;k++)values[k]=component(p?p+k*componentSize(g->normal.type):nullptr,g->normal.type,false);normal={values[0],values[1],values[2],0};}
 Vec4 view=g->modelViewStack.back()*pos,clip=g->projectionStack.back()*view;Vec4 base=g->color.enabled?color:g->currentColor;
 if(g->caps[GL_LIGHTING]){Vec4 n=normalized3(g->modelViewStack.back()*normal),light=g->globalAmbient;for(int k=0;k<2;k++)if(g->caps[GL_LIGHT0+k]){Vec4 d=g->lights[k].position;if(d.w!=0)d={d.x-view.x,d.y-view.y,d.z-view.z,0};d=normalized3(d);float dot=std::max(0.f,n.x*d.x+n.y*d.y+n.z*d.z);light=light+g->lights[k].ambient+g->lights[k].diffuse*dot;}base=base*light;base.x=clampf(base.x,0,1);base.y=clampf(base.y,0,1);base.z=clampf(base.z,0,1);base.w=clampf(base.w,0,1);}
 return{clip,base,uv[0],uv[1],-view.z};
}
static bool depthPasses(GLenum f,float v,float old){switch(f){case GL_NEVER:return false;case GL_LESS:return v<old;case GL_EQUAL:return std::fabs(v-old)<1e-7f;case GL_LEQUAL:return v<=old;case GL_GREATER:return v>old;case GL_NOTEQUAL:return v!=old;case GL_GEQUAL:return v>=old;default:return true;}}
static bool alphaPasses(float v){switch(g->alphaFunc){case GL_NEVER:return false;case GL_LESS:return v<g->alphaRef;case GL_EQUAL:return std::fabs(v-g->alphaRef)<1e-5f;case GL_LEQUAL:return v<=g->alphaRef;case GL_GREATER:return v>g->alphaRef;case GL_NOTEQUAL:return std::fabs(v-g->alphaRef)>=1e-5f;case GL_GEQUAL:return v>=g->alphaRef;default:return true;}}
static int wrap(float v,int size,GLint mode){if(size<=1)return 0;if(mode==GL_CLAMP_TO_EDGE)return std::max(0,std::min(size-1,(int)std::floor(v*size)));float f=v-std::floor(v);int x=(int)std::floor(f*size);return std::max(0,std::min(size-1,x));}
static Vec4 texel(const TextureState&t,int x,int y){if(x<0||y<0||x>=t.width||y>=t.height)return{};const uint8_t*p=&t.pixels[((size_t)y*t.width+x)*4];return{p[0]/255.f,p[1]/255.f,p[2]/255.f,p[3]/255.f};}
static Vec4 sampleTexture(float u,float v){auto it=g->textures.find(g->boundTexture);if(!g->caps[GL_TEXTURE_2D]||it==g->textures.end()||it->second.pixels.empty())return{1,1,1,1};auto&t=it->second;int x=wrap(u,t.width,t.wrapS),y=wrap(v,t.height,t.wrapT);if(t.magFilter==GL_NEAREST)return texel(t,x,y);float fx=u*t.width-.5f,fy=v*t.height-.5f;int x0=(int)std::floor(fx),y0=(int)std::floor(fy);float ax=fx-x0,ay=fy-y0;auto get=[&](int xx,int yy){return texel(t,wrap((xx+.5f)/t.width,t.width,t.wrapS),wrap((yy+.5f)/t.height,t.height,t.wrapT));};return mix(mix(get(x0,y0),get(x0+1,y0),ax),mix(get(x0,y0+1),get(x0+1,y0+1),ax),ay);}
static Vec4 blendFactor(GLenum f,const Vec4&s,const Vec4&d){switch(f){case GL_ZERO:return{0,0,0,0};case GL_ONE:return{1,1,1,1};case GL_SRC_COLOR:return s;case GL_ONE_MINUS_SRC_COLOR:return{1-s.x,1-s.y,1-s.z,1-s.w};case GL_SRC_ALPHA:return{s.w,s.w,s.w,s.w};case GL_ONE_MINUS_SRC_ALPHA:return{1-s.w,1-s.w,1-s.w,1-s.w};case GL_DST_ALPHA:return{d.w,d.w,d.w,d.w};case GL_ONE_MINUS_DST_ALPHA:return{1-d.w,1-d.w,1-d.w,1-d.w};case GL_DST_COLOR:return d;case GL_ONE_MINUS_DST_COLOR:return{1-d.x,1-d.y,1-d.z,1-d.w};case GL_SRC_ALPHA_SATURATE:{float a=std::min(s.w,1-d.w);return{a,a,a,1};}default:return{1,1,1,1};}}
static bool visible(int x,int y){if(x<0||y<0||x>=g->width||y>=g->height)return false;if(g->caps[GL_SCISSOR_TEST]){int bottom=g->height-g->scissor[1]-g->scissor[3];if(x<g->scissor[0]||x>=g->scissor[0]+g->scissor[2]||y<bottom||y>=bottom+g->scissor[3])return false;}return true;}
static void fragment(int x,int y,float z,const Projected&a,const Projected&b,const Projected&c,float l0,float l1,float l2){
 if(!visible(x,y)||z<g->depthNear||z>g->depthFar)return;size_t idx=(size_t)y*g->width+x;if(g->caps[GL_DEPTH_TEST]&&!depthPasses(g->depthFunc,z,g->depth[idx]))return;
 float iw=l0*a.invW+l1*b.invW+l2*c.invW;if(std::fabs(iw)<1e-8f)return;Vec4 col=(a.color*(l0*a.invW)+b.color*(l1*b.invW)+c.color*(l2*c.invW))*(1/iw);float u=(l0*a.invW*a.u+l1*b.invW*b.u+l2*c.invW*c.u)/iw,v=(l0*a.invW*a.v+l1*b.invW*b.v+l2*c.invW*c.v)/iw;float viewDepth=(l0*a.invW*a.viewDepth+l1*b.invW*b.viewDepth+l2*c.invW*c.viewDepth)/iw;
 col=col*sampleTexture(u,v);if(g->caps[GL_ALPHA_TEST]&&!alphaPasses(col.w))return;
 if(g->caps[GL_FOG]){float f=1;if(g->fogMode==GL_LINEAR)f=clampf((g->fogEnd-viewDepth)/std::max(.00001f,g->fogEnd-g->fogStart),0,1);else{float d=std::max(0.f,viewDepth)*g->fogDensity;f=g->fogMode==GL_EXP?std::exp(-d):std::exp(-d*d);}col=mix(g->fogColor,col,f);}
 uint8_t*p=&g->framebuffer[idx*4];Vec4 dst{p[0]/255.f,p[1]/255.f,p[2]/255.f,p[3]/255.f};if(g->caps[GL_BLEND]){Vec4 a=col*blendFactor(g->blendSrc,col,dst)+dst*blendFactor(g->blendDst,col,dst);col=a;}
 float values[4]={col.x,col.y,col.z,col.w};for(int k=0;k<4;k++)if(g->colorMask[k])p[k]=(uint8_t)std::lround(clampf(values[k],0,1)*255);if(g->caps[GL_DEPTH_TEST]&&g->depthMask)g->depth[idx]=z;
}
static Projected project(const Varyings&v){float iw=1/v.clip.w,nx=v.clip.x*iw,ny=v.clip.y*iw,nz=v.clip.z*iw;return{g->viewport[0]+(nx*.5f+.5f)*g->viewport[2],g->height-(g->viewport[1]+(ny*.5f+.5f)*g->viewport[3]),(nz*.5f+.5f)*(g->depthFar-g->depthNear)+g->depthNear,iw,v.u,v.v,v.viewDepth,v.color};}
static float edge(const Projected&a,const Projected&b,float x,float y){return(x-a.x)*(b.y-a.y)-(y-a.y)*(b.x-a.x);}
static void triangleRaw(const Varyings&a,const Varyings&b,const Varyings&c){
 Projected p[3]={project(a),project(b),project(c)};float area=edge(p[0],p[1],p[2].x,p[2].y);if(std::fabs(area)<1e-7f)return;
 if(g->caps[GL_CULL_FACE]){int sign=g->frontFace==GL_CCW?1:-1;bool front=area*sign>0;if((g->cullFace==GL_BACK&&!front)||(g->cullFace==GL_FRONT&&front))return;}
 int minx=std::max(0,(int)std::floor(std::min({p[0].x,p[1].x,p[2].x}))),maxx=std::min(g->width-1,(int)std::ceil(std::max({p[0].x,p[1].x,p[2].x})));int miny=std::max(0,(int)std::floor(std::min({p[0].y,p[1].y,p[2].y}))),maxy=std::min(g->height-1,(int)std::ceil(std::max({p[0].y,p[1].y,p[2].y})));
 for(int y=miny;y<=maxy;y++)for(int x=minx;x<=maxx;x++){float px=x+.5f,py=y+.5f,l0=edge(p[1],p[2],px,py)/area,l1=edge(p[2],p[0],px,py)/area,l2=edge(p[0],p[1],px,py)/area;if(l0>=-1e-6f&&l1>=-1e-6f&&l2>=-1e-6f){float z=l0*p[0].z+l1*p[1].z+l2*p[2].z;if(g->caps[GL_POLYGON_OFFSET_FILL])z+=g->polygonUnits*1e-5f+g->polygonFactor*1e-5f;fragment(x,y,z,p[0],p[1],p[2],l0,l1,l2);}}
}
static std::vector<Varyings> clipPlane(const std::vector<Varyings>&in,bool nearPlane){std::vector<Varyings> out;if(in.empty())return out;auto dist=[&](const Varyings&v){return nearPlane?v.clip.z+v.clip.w:v.clip.w-v.clip.z;};for(size_t i=0;i<in.size();i++){auto&a=in[i],&b=in[(i+1)%in.size()];float da=dist(a),db=dist(b);bool ia=da>=0,ib=db>=0;if(ia)out.push_back(a);if(ia!=ib)out.push_back(mix(a,b,da/(da-db)));}return out;}
static void triangle(const Varyings&a,const Varyings&b,const Varyings&c){auto v=clipPlane({a,b,c},true);v=clipPlane(v,false);for(size_t i=1;i+1<v.size();i++)triangleRaw(v[0],v[i],v[i+1]);}
static void lineRaw(const Varyings&a,const Varyings&b){Projected p=project(a),q=project(b);int steps=std::max(1,(int)std::ceil(std::max(std::fabs(q.x-p.x),std::fabs(q.y-p.y))));for(int i=0;i<=steps;i++){float t=(float)i/steps;Projected m=mix(p,q,t);fragment((int)std::floor(m.x),(int)std::floor(m.y),m.z+(g->caps[GL_POLYGON_OFFSET_LINE]?g->polygonUnits*1e-5f:0),p,p,q,1-t,0,t);}}
static void line(const Varyings&a,const Varyings&b){float da=a.clip.z+a.clip.w,db=b.clip.z+b.clip.w;if(da<0&&db<0)return;Varyings x=a,y=b;if(da<0||db<0){float t=da/(da-db);if(da<0)x=mix(a,b,t);else y=mix(a,b,t);}lineRaw(x,y);}
static void draw(GLenum mode,GLint first,GLsizei count){if(!g||count<=0)return;std::vector<Varyings> v;v.reserve(count);for(int i=0;i<count;i++)v.push_back(vertexAt(first+i));
 if(g->stageActive&&g->diagnosticTextures.insert(g->boundTexture).second){auto it=g->textures.find(g->boundTexture);if(it!=g->textures.end()&&it->second.width>0&&it->second.height>0){auto&t=it->second;Vec4 a=texel(t,0,0),b=texel(t,t.width/2,t.height/2),c=texel(t,t.width/4,t.height/4);std::fprintf(stderr,"MCPE_DRAW_TEXTURE id=%u size=%dx%d checksum=%llu firstUV=%.4f,%.4f p00=%.3f,%.3f,%.3f,%.3f pMid=%.3f,%.3f,%.3f,%.3f pQuarter=%.3f,%.3f,%.3f,%.3f\n",g->boundTexture,t.width,t.height,(unsigned long long)t.checksum,v[0].u,v[0].v,a.x,a.y,a.z,a.w,b.x,b.y,b.z,b.w,c.x,c.y,c.z,c.w);}}
 size_t beforeBlack=0,beforeNear=0;if(g->stageActive)for(size_t i=0;i<g->framebuffer.size();i+=4){unsigned int m=std::max(g->framebuffer[i],std::max(g->framebuffer[i+1],g->framebuffer[i+2]));if(m==0)beforeBlack++;if(m<10)beforeNear++;}
 if(mode==GL_TRIANGLES)for(int i=0;i+2<count;i+=3)triangle(v[i],v[i+1],v[i+2]);else if(mode==GL_TRIANGLE_STRIP)for(int i=0;i+2<count;i++){if(i&1)triangle(v[i+1],v[i],v[i+2]);else triangle(v[i],v[i+1],v[i+2]);}else if(mode==GL_TRIANGLE_FAN)for(int i=1;i+1<count;i++)triangle(v[0],v[i],v[i+1]);else if(mode==GL_QUADS)for(int i=0;i+3<count;i+=4){triangle(v[i],v[i+1],v[i+2]);triangle(v[i],v[i+2],v[i+3]);}else if(mode==GL_LINES)for(int i=0;i+1<count;i+=2)line(v[i],v[i+1]);else if(mode==GL_LINE_STRIP)for(int i=0;i+1<count;i++)line(v[i],v[i+1]);else if(mode==GL_LINE_LOOP){for(int i=0;i+1<count;i++)line(v[i],v[i+1]);if(count>1)line(v[count-1],v[0]);}else if(mode==GL_POINTS)for(auto&p:v){Projected q=project(p);fragment((int)q.x,(int)q.y,q.z,q,q,q,1,0,0);}
 if(g->stageActive){size_t afterBlack=0,afterNear=0;for(size_t i=0;i<g->framebuffer.size();i+=4){unsigned int m=std::max(g->framebuffer[i],std::max(g->framebuffer[i+1],g->framebuffer[i+2]));if(m==0)afterBlack++;if(m<10)afterNear++;}if(afterBlack>beforeBlack||afterNear>beforeNear){auto&c=v[0].color;std::fprintf(stderr,"MCPE_DRAW_DARK mode=%u count=%d texture=%u vbo=%u newBlack=%lld newNear=%lld colorArray=%d current=%.3f,%.3f,%.3f,%.3f vertexColor=%.3f,%.3f,%.3f,%.3f uv=%.4f,%.4f depth=%d/%d blend=%d alpha=%d\n",(unsigned int)mode,count,g->boundTexture,g->vertex.buffer,(long long)afterBlack-(long long)beforeBlack,(long long)afterNear-(long long)beforeNear,g->color.enabled?1:0,g->currentColor.x,g->currentColor.y,g->currentColor.z,g->currentColor.w,c.x,c.y,c.z,c.w,v[0].u,v[0].v,g->caps[GL_DEPTH_TEST]?1:0,g->depthMask?1:0,g->caps[GL_BLEND]?1:0,g->caps[GL_ALPHA_TEST]?1:0);}}
}
static std::vector<uint8_t> rgbaPixels(GLsizei w,GLsizei h,GLenum format,GLenum type,const void*data){std::vector<uint8_t>out((size_t)std::max(0,w)*std::max(0,h)*4,255);if(!data||w<=0||h<=0)return out;int channels=format==GL_RGBA?4:(format==GL_RGB?3:(format==GL_LUMINANCE_ALPHA?2:1));for(size_t i=0;i<(size_t)w*h;i++){uint8_t*d=&out[i*4];if(type==GL_UNSIGNED_SHORT_5_6_5){uint16_t v;std::memcpy(&v,(const uint8_t*)data+i*2,2);d[0]=((v>>11)&31)*255/31;d[1]=((v>>5)&63)*255/63;d[2]=(v&31)*255/31;continue;}if(type==GL_UNSIGNED_SHORT_4_4_4_4){uint16_t v;std::memcpy(&v,(const uint8_t*)data+i*2,2);d[0]=((v>>12)&15)*17;d[1]=((v>>8)&15)*17;d[2]=((v>>4)&15)*17;d[3]=(v&15)*17;continue;}if(type==GL_UNSIGNED_SHORT_5_5_5_1){uint16_t v;std::memcpy(&v,(const uint8_t*)data+i*2,2);d[0]=((v>>11)&31)*255/31;d[1]=((v>>6)&31)*255/31;d[2]=((v>>1)&31)*255/31;d[3]=(v&1)?255:0;continue;}const uint8_t*s=(const uint8_t*)data+i*channels;if(format==GL_LUMINANCE){d[0]=d[1]=d[2]=s[0];d[3]=255;}else if(format==GL_LUMINANCE_ALPHA){d[0]=d[1]=d[2]=s[0];d[3]=s[1];}else if(format==GL_ALPHA){d[0]=d[1]=d[2]=255;d[3]=s[0];}else{for(int c=0;c<channels;c++)d[c]=s[c];if(channels==3)d[3]=255;}}return out;}
static void upload(TextureState&t,int x,int y,int w,int h,GLenum format,GLenum type,const void*p,bool allocate){if(allocate){t.width=w;t.height=h;t.pixels.assign((size_t)w*h*4,0);}if(w<0||h<0||x<0||y<0||x+w>t.width||y+h>t.height){setError(GL_INVALID_VALUE);return;}auto rgba=rgbaPixels(w,h,format,type,p);for(int j=0;j<h;j++)std::memcpy(&t.pixels[((size_t)(y+j)*t.width+x)*4],&rgba[(size_t)j*w*4],w*4);t.checksum=0;for(uint8_t b:t.pixels)t.checksum=t.checksum*131+b;}
static void replay(GLuint id){auto it=g->lists.find(id);if(it==g->lists.end())return;bool old=g->replaying;g->replaying=true;auto commands=it->second.commands;for(auto&c:commands)c();g->replaying=old;}
}

extern "C" {
int WatchGLCreateContext(int w,int h){if(g)delete g;g=new Context();if(!g->initialize(w,h)){delete g;g=nullptr;return 0;}return 1;}
void WatchGLResize(int w,int h){if(g)g->resize(w,h);}void WatchGLBeginFrame(void){if(g)g->beginFrame();}
int WatchGLEndFrame(uint8_t*p,int n){return g?g->endFrame(p,n):0;}void WatchGLDestroyContext(void){delete g;g=nullptr;}int WatchGLWidth(void){return g?g->width:0;}int WatchGLHeight(void){return g?g->height:0;}
uint64_t WatchGLInvalidVertexReads(void){return g?g->invalidVertexReads:0;}
void WatchGLSetStageDiagnostics(int enabled){if(g)g->stageDiagnostics=enabled!=0;}
void WatchGLStage(const char* stage){if(g)g->stage(stage?stage:"unknown");}
void glAlphaFunc(GLenum f,GLfloat r){if(record([=]{glAlphaFunc(f,r);}))return;if(g){g->alphaFunc=f;g->alphaRef=r;}}
void glBindBuffer(GLenum t,GLuint b){if(record([=]{glBindBuffer(t,b);}))return;if(g&&t==GL_ARRAY_BUFFER)g->boundBuffer=b;}
void glBindTexture(GLenum t,GLuint x){if(record([=]{glBindTexture(t,x);}))return;if(g&&t==GL_TEXTURE_2D)g->boundTexture=x;}
void glBlendFunc(GLenum s,GLenum d){if(record([=]{glBlendFunc(s,d);}))return;if(g){g->blendSrc=s;g->blendDst=d;}}
void glBufferData(GLenum t,GLsizeiptr n,const void*data,GLenum){if(!g||t!=GL_ARRAY_BUFFER||n<0){setError(GL_INVALID_VALUE);return;}auto&b=g->buffers[g->boundBuffer];b.bytes.resize(n);if(data&&n)std::memcpy(b.bytes.data(),data,n);}
void glBufferSubData(GLenum t,GLintptr off,GLsizeiptr n,const void*data){if(!g||t!=GL_ARRAY_BUFFER)return;auto&b=g->buffers[g->boundBuffer].bytes;if(off<0||n<0||off+n>(GLintptr)b.size()){setError(GL_INVALID_VALUE);return;}if(data)std::memcpy(b.data()+off,data,n);}
void glCallList(GLuint id){if(record([=]{glCallList(id);}))return;if(g)replay(id);}
void glCallLists(GLsizei n,GLenum type,const GLvoid*p){std::vector<GLuint>ids;for(int i=0;i<n;i++){if(type==GL_UNSIGNED_INT)ids.push_back(((const GLuint*)p)[i]);else if(type==GL_UNSIGNED_BYTE)ids.push_back(((const GLubyte*)p)[i]);else if(type==GL_INT)ids.push_back(((const GLint*)p)[i]);}if(record([=]{glCallLists((GLsizei)ids.size(),GL_UNSIGNED_INT,ids.data());}))return;for(auto id:ids)replay(id);}
void glClear(GLbitfield m){if(record([=]{glClear(m);}))return;if(!g)return;uint8_t c[4]={(uint8_t)(clampf(g->clearColorValue.x,0,1)*255),(uint8_t)(clampf(g->clearColorValue.y,0,1)*255),(uint8_t)(clampf(g->clearColorValue.z,0,1)*255),(uint8_t)(clampf(g->clearColorValue.w,0,1)*255)};for(int y=0;y<g->height;y++)for(int x=0;x<g->width;x++){if(!visible(x,y))continue;size_t i=(size_t)y*g->width+x;if(m&GL_COLOR_BUFFER_BIT)std::memcpy(&g->framebuffer[i*4],c,4);if(m&GL_DEPTH_BUFFER_BIT)g->depth[i]=g->clearDepthValue;}}
void glClearColor(GLfloat r,GLfloat gr,GLfloat b,GLfloat a){if(record([=]{glClearColor(r,gr,b,a);}))return;if(g){g->clearColorValue={r,gr,b,a};}}
void glClearDepthf(GLfloat d){if(record([=]{glClearDepthf(d);}))return;if(g)g->clearDepthValue=d;}
void glColor3f(GLfloat r,GLfloat gr,GLfloat b){glColor4f(r,gr,b,1);}void glColor4f(GLfloat r,GLfloat gr,GLfloat b,GLfloat a){if(record([=]{glColor4f(r,gr,b,a);}))return;if(g)g->currentColor={r,gr,b,a};}
void glColorMask(GLboolean r,GLboolean gr,GLboolean b,GLboolean a){if(record([=]{glColorMask(r,gr,b,a);}))return;if(g){g->colorMask[0]=r;g->colorMask[1]=gr;g->colorMask[2]=b;g->colorMask[3]=a;}}
void glColorMaterial(GLenum f,GLenum m){if(record([=]{glColorMaterial(f,m);}))return;}
void glColorPointer(GLint s,GLenum t,GLsizei st,const void*p){if(record([=]{glColorPointer(s,t,st,p);}))return;if(g)g->color={s,t,st,p,g->boundBuffer,g->color.enabled};}
void glCompressedTexImage2D(GLenum,GLint,GLenum,GLsizei,GLsizei,GLint,GLsizei,const void*){setError(GL_INVALID_OPERATION);}void glCullFace(GLenum m){if(record([=]{glCullFace(m);}))return;if(g)g->cullFace=m;}
void glDeleteBuffers(GLsizei n,const GLuint*ids){if(g)for(int i=0;i<n;i++)g->buffers.erase(ids[i]);}void glDeleteLists(GLuint id,GLsizei n){if(g)for(int i=0;i<n;i++)g->lists.erase(id+i);}void glDeleteTextures(GLsizei n,const GLuint*ids){if(g)for(int i=0;i<n;i++)g->textures.erase(ids[i]);}
void glDepthFunc(GLenum f){if(record([=]{glDepthFunc(f);}))return;if(g)g->depthFunc=f;}void glDepthMask(GLboolean f){if(record([=]{glDepthMask(f);}))return;if(g)g->depthMask=f;}void glDepthRangef(GLfloat n,GLfloat f){if(record([=]{glDepthRangef(n,f);}))return;if(g){g->depthNear=n;g->depthFar=f;}}
void glDisable(GLenum c){if(record([=]{glDisable(c);}))return;if(g)g->caps[c]=false;}void glDisableClientState(GLenum a){if(record([=]{glDisableClientState(a);}))return;if(!g)return;if(a==GL_VERTEX_ARRAY)g->vertex.enabled=false;else if(a==GL_TEXTURE_COORD_ARRAY)g->texCoord.enabled=false;else if(a==GL_COLOR_ARRAY)g->color.enabled=false;else if(a==GL_NORMAL_ARRAY)g->normal.enabled=false;}
void glDrawArrays(GLenum m,GLint f,GLsizei n){if(record([=]{glDrawArrays(m,f,n);}))return;draw(m,f,n);}
void glEnable(GLenum c){if(record([=]{glEnable(c);}))return;if(g)g->caps[c]=true;}void glEnableClientState(GLenum a){if(record([=]{glEnableClientState(a);}))return;if(!g)return;if(a==GL_VERTEX_ARRAY)g->vertex.enabled=true;else if(a==GL_TEXTURE_COORD_ARRAY)g->texCoord.enabled=true;else if(a==GL_COLOR_ARRAY)g->color.enabled=true;else if(a==GL_NORMAL_ARRAY)g->normal.enabled=true;}
void glEndList(void){if(g)g->recordingList=0;}void glFinish(void){}void glFlush(void){}
void glFogf(GLenum p,GLfloat v){if(record([=]{glFogf(p,v);}))return;if(!g)return;if(p==GL_FOG_START)g->fogStart=v;else if(p==GL_FOG_END)g->fogEnd=v;else if(p==GL_FOG_DENSITY)g->fogDensity=v;else if(p==GL_FOG_MODE)g->fogMode=(GLenum)v;}
void glFogfv(GLenum p,const GLfloat*v){if(p==GL_FOG_COLOR){Vec4 c{v[0],v[1],v[2],v[3]};if(record([=]{float a[4]={c.x,c.y,c.z,c.w};glFogfv(p,a);}))return;if(g)g->fogColor=c;}else glFogf(p,*v);}void glFogi(GLenum p,GLint v){glFogf(p,(GLfloat)v);}void glFogx(GLenum p,GLfixed v){glFogf(p,p==GL_FOG_MODE?(GLfloat)v:v/65536.f);}
void glFrontFace(GLenum m){if(record([=]{glFrontFace(m);}))return;if(g)g->frontFace=m;}void glGenBuffers(GLsizei n,GLuint*ids){if(g)for(int i=0;i<n;i++){ids[i]=g->nextBuffer++;g->buffers[ids[i]]={};}}GLuint glGenLists(GLsizei n){if(!g||n<=0)return 0;GLuint id=g->nextList;g->nextList+=n;return id;}void glGenTextures(GLsizei n,GLuint*ids){if(g)for(int i=0;i<n;i++){ids[i]=g->nextTexture++;g->textures[ids[i]]=TextureState{};}}
GLenum glGetError(void){if(!g)return GL_NO_ERROR;auto e=g->error;g->error=GL_NO_ERROR;return e;}
void glGetFloatv(GLenum p,GLfloat*d){if(!g)return;if(p==GL_MODELVIEW_MATRIX)std::memcpy(d,g->modelViewStack.back().m,64);else if(p==GL_PROJECTION_MATRIX)std::memcpy(d,g->projectionStack.back().m,64);else if(p==GL_TEXTURE_MATRIX)std::memcpy(d,g->textureStack.back().m,64);else if(p==GL_CURRENT_COLOR){d[0]=g->currentColor.x;d[1]=g->currentColor.y;d[2]=g->currentColor.z;d[3]=g->currentColor.w;}else if(p==GL_FOG_COLOR){d[0]=g->fogColor.x;d[1]=g->fogColor.y;d[2]=g->fogColor.z;d[3]=g->fogColor.w;}}
void glGetIntegerv(GLenum p,GLint*d){if(!g)return;if(p==GL_VIEWPORT)for(int i=0;i<4;i++)d[i]=g->viewport[i];else if(p==GL_SCISSOR_BOX)for(int i=0;i<4;i++)d[i]=g->scissor[i];else if(p==GL_TEXTURE_BINDING_2D)*d=g->boundTexture;else if(p==GL_MAX_TEXTURE_SIZE)*d=4096;else if(p==GL_MAX_LIGHTS)*d=2;}
const GLubyte*glGetString(GLenum n){if(n==GL_VENDOR)return(const GLubyte*)"DoubaoWork";if(n==GL_RENDERER)return(const GLubyte*)"Apple Watch software rasterizer";if(n==GL_VERSION)return(const GLubyte*)"OpenGL ES-CM 1.1 software compatibility";return(const GLubyte*)"";}void glHint(GLenum,GLenum){}
void glLightfv(GLenum l,GLenum p,const GLfloat*v){Vec4 x{v[0],v[1],v[2],p==GL_POSITION?v[3]:1};if(record([=]{float a[4]={x.x,x.y,x.z,x.w};glLightfv(l,p,a);}))return;if(!g)return;int i=l-GL_LIGHT0;if(i<0||i>1)return;if(p==GL_POSITION){auto a=g->modelViewStack.back()*x;g->lights[i].position=a;}else if(p==GL_DIFFUSE)g->lights[i].diffuse=x;else if(p==GL_AMBIENT)g->lights[i].ambient=x;else if(p==GL_SPECULAR)g->lights[i].specular=x;}
void glLightModelfv(GLenum p,const GLfloat*v){Vec4 x{v[0],v[1],v[2],v[3]};if(record([=]{float a[4]={x.x,x.y,x.z,x.w};glLightModelfv(p,a);}))return;if(g&&p==GL_LIGHT_MODEL_AMBIENT)g->globalAmbient=x;}void glLineWidth(GLfloat){}
void glLoadIdentity(void){if(record([]{glLoadIdentity();}))return;if(g)g->matrix()=Mat4{};}
void glLoadMatrixf(const GLfloat*m){std::array<GLfloat,16>a;std::memcpy(a.data(),m,64);if(record([=]{glLoadMatrixf(a.data());}))return;if(g)g->matrix()=fromGL(m);}void glMatrixMode(GLenum m){if(record([=]{glMatrixMode(m);}))return;if(g)g->matrixMode=m;}
void glMultMatrixf(const GLfloat*m){std::array<GLfloat,16>a;std::memcpy(a.data(),m,64);if(record([=]{glMultMatrixf(a.data());}))return;if(g)g->matrix()=g->matrix()*fromGL(m);}void glNewList(GLuint id,GLenum){if(g){g->lists[id].commands.clear();g->recordingList=id;}}
void glNormal3f(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glNormal3f(x,y,z);}))return;if(g)g->currentNormal={x,y,z,0};}void glNormalPointer(GLenum t,GLsizei s,const void*p){if(record([=]{glNormalPointer(t,s,p);}))return;if(g){g->normal.type=t;g->normal.stride=s;g->normal.pointer=p;g->normal.buffer=g->boundBuffer;}}
void glOrthof(GLfloat l,GLfloat r,GLfloat b,GLfloat t,GLfloat n,GLfloat f){if(record([=]{glOrthof(l,r,b,t,n,f);}))return;Mat4 m;m.m[0]=2/(r-l);m.m[5]=2/(t-b);m.m[10]=-2/(f-n);m.m[12]=-(r+l)/(r-l);m.m[13]=-(t+b)/(t-b);m.m[14]=-(f+n)/(f-n);if(g)g->matrix()=g->matrix()*m;}
void glPolygonMode(GLenum,GLenum){}void glPolygonOffset(GLfloat f,GLfloat u){if(record([=]{glPolygonOffset(f,u);}))return;if(g){g->polygonFactor=f;g->polygonUnits=u;}}void glPopMatrix(void){if(record([]{glPopMatrix();}))return;if(g&&g->stack().size()>1)g->stack().pop_back();else setError(GL_STACK_UNDERFLOW);}void glPushMatrix(void){if(record([]{glPushMatrix();}))return;if(!g)return;if(g->stack().size()>=32){setError(GL_STACK_OVERFLOW);return;}g->stack().push_back(g->stack().back());}
void glReadPixels(GLint x,GLint y,GLsizei w,GLsizei h,GLenum format,GLenum type,void*p){if(!g||format!=GL_RGBA||type!=GL_UNSIGNED_BYTE){setError(GL_INVALID_OPERATION);return;}for(int j=0;j<h;j++)for(int i=0;i<w;i++){int sx=x+i,sy=g->height-y-h+j;if(sx>=0&&sy>=0&&sx<g->width&&sy<g->height)std::memcpy((uint8_t*)p+((size_t)j*w+i)*4,&g->framebuffer[((size_t)sy*g->width+sx)*4],4);}}
void glRotatef(GLfloat a,GLfloat x,GLfloat y,GLfloat z){if(record([=]{glRotatef(a,x,y,z);}))return;if(g)g->matrix()=g->matrix()*rotation(a,x,y,z);}void glScalef(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glScalef(x,y,z);}))return;if(g)g->matrix()=g->matrix()*scale(x,y,z);}void glScissor(GLint x,GLint y,GLsizei w,GLsizei h){if(record([=]{glScissor(x,y,w,h);}))return;if(g){g->scissor[0]=x;g->scissor[1]=y;g->scissor[2]=w;g->scissor[3]=h;}}void glShadeModel(GLenum){}
void glTexCoordPointer(GLint s,GLenum t,GLsizei st,const void*p){if(record([=]{glTexCoordPointer(s,t,st,p);}))return;if(g)g->texCoord={s,t,st,p,g->boundBuffer,g->texCoord.enabled};}
void glTexImage2D(GLenum target,GLint level,GLenum internal,GLsizei w,GLsizei h,GLint border,GLenum format,GLenum type,const void*p){if(record([=]{glTexImage2D(target,level,internal,w,h,border,format,type,p);}))return;if(!g||target!=GL_TEXTURE_2D||level!=0||border!=0){setError(GL_INVALID_VALUE);return;}upload(g->textures[g->boundTexture],0,0,w,h,format,type,p,true);}
void glTexParameteri(GLenum target,GLenum p,GLint v){if(record([=]{glTexParameteri(target,p,v);}))return;if(!g||target!=GL_TEXTURE_2D)return;auto&t=g->textures[g->boundTexture];if(p==GL_TEXTURE_MIN_FILTER)t.minFilter=v;else if(p==GL_TEXTURE_MAG_FILTER)t.magFilter=v;else if(p==GL_TEXTURE_WRAP_S)t.wrapS=v;else if(p==GL_TEXTURE_WRAP_T)t.wrapT=v;}
void glTexSubImage2D(GLenum target,GLint level,GLint x,GLint y,GLsizei w,GLsizei h,GLenum format,GLenum type,const void*p){if(record([=]{glTexSubImage2D(target,level,x,y,w,h,format,type,p);}))return;if(!g||target!=GL_TEXTURE_2D||level!=0){setError(GL_INVALID_VALUE);return;}if(g->stageDiagnostics)std::fprintf(stderr,"MCPE_TEXTURE_SUB id=%u pos=%d,%d size=%dx%d recording=%u replay=%d\n",g->boundTexture,x,y,w,h,g->recordingList,g->replaying?1:0);upload(g->textures[g->boundTexture],x,y,w,h,format,type,p,false);}
void glTranslatef(GLfloat x,GLfloat y,GLfloat z){if(record([=]{glTranslatef(x,y,z);}))return;if(g)g->matrix()=g->matrix()*translation(x,y,z);}void glVertexPointer(GLint s,GLenum t,GLsizei st,const void*p){if(record([=]{glVertexPointer(s,t,st,p);}))return;if(g)g->vertex={s,t,st,p,g->boundBuffer,g->vertex.enabled};}void glViewport(GLint x,GLint y,GLsizei w,GLsizei h){if(record([=]{glViewport(x,y,w,h);}))return;if(g){g->viewport[0]=x;g->viewport[1]=y;g->viewport[2]=w;g->viewport[3]=h;}}
}
