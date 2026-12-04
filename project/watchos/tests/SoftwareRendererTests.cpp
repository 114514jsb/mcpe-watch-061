#include <GLES/gl.h>
#include "../MinecraftPEWatch/Renderer/WatchGLRenderer.h"
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>

static void check(bool condition,const char* expression){if(!condition){std::fprintf(stderr,"FAILED: %s\n",expression);std::abort();}}
#define CHECK(condition) check((condition),#condition)

static std::vector<uint8_t> pixels(64*64*4);
static void present(){int ok=WatchGLEndFrame(pixels.data(),(int)pixels.size());CHECK(ok==1);}
static const uint8_t* pixel(int x,int y){return &pixels[((size_t)y*64+x)*4];}
static void expect(int x,int y,int r,int g,int b){present();auto*p=pixel(x,y);if(std::abs((int)p[0]-r)>2||std::abs((int)p[1]-g)>2||std::abs((int)p[2]-b)>2){std::fprintf(stderr,"pixel %d,%d = %d,%d,%d expected %d,%d,%d\n",x,y,p[0],p[1],p[2],r,g,b);std::abort();}}

int main(){
    int created=WatchGLCreateContext(64,64);CHECK(created==1);
    glViewport(0,0,64,64);
    glClearColor(1,0,0,1);glClear(GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT);
    std::vector<uint8_t> readback(64*64*4);glReadPixels(0,0,64,64,GL_RGBA,GL_UNSIGNED_BYTE,readback.data());
    CHECK(readback[0]==255&&readback[1]==0&&readback[2]==0);
    expect(10,10,255,0,0);

    glMatrixMode(GL_PROJECTION);glLoadIdentity();glOrthof(0,64,0,64,-1,1);
    glMatrixMode(GL_MODELVIEW);glLoadIdentity();
    glDisable(GL_TEXTURE_2D);glDisable(GL_LIGHTING);glDisable(GL_CULL_FACE);glDisable(GL_BLEND);glDisable(GL_ALPHA_TEST);glDisable(GL_FOG);glDisable(GL_DEPTH_TEST);
    static const float triangle[]={0,0,0,64,0,0,0,64,0};
    glEnableClientState(GL_VERTEX_ARRAY);glVertexPointer(3,GL_FLOAT,0,triangle);
    glColor4f(0,1,0,1);glDrawArrays(GL_TRIANGLES,0,3);
    expect(10,53,0,255,0);

    GLuint buffer=0;glGenBuffers(1,&buffer);glBindBuffer(GL_ARRAY_BUFFER,buffer);
    static const float vbo[]={16,16,0,32,16,0,16,32,0};
    glBufferData(GL_ARRAY_BUFFER,sizeof(vbo),vbo,GL_STATIC_DRAW);glVertexPointer(3,GL_FLOAT,0,(const void*)0);
    glColor4f(0,0,1,1);glDrawArrays(GL_TRIANGLES,0,3);
    expect(18,45,0,0,255);
    glBindBuffer(GL_ARRAY_BUFFER,0);

    // An enabled color array replaces the current color; it is not modulated by it.
    static const uint8_t whiteColors[]={255,255,255,255,255,255,255,255,255,255,255,255};
    glVertexPointer(3,GL_FLOAT,0,triangle);glColorPointer(4,GL_UNSIGNED_BYTE,0,whiteColors);glEnableClientState(GL_COLOR_ARRAY);
    glColor4f(0.1f,0.05f,0.01f,0.2f);glDrawArrays(GL_TRIANGLES,0,3);
    expect(10,53,255,255,255);
    glDisableClientState(GL_COLOR_ARRAY);

    GLuint texture=0;glGenTextures(1,&texture);glBindTexture(GL_TEXTURE_2D,texture);
    const uint8_t white[]={255,255,255,255};glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA,1,1,0,GL_RGBA,GL_UNSIGNED_BYTE,white);
    glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_NEAREST);
    glEnable(GL_TEXTURE_2D);static const float quad[]={32,32,0,64,32,0,32,64,0,64,32,0,64,64,0,32,64,0};
    static const float uv[]={0,0,1,0,0,1,1,0,1,1,0,1};glVertexPointer(3,GL_FLOAT,0,quad);glEnableClientState(GL_TEXTURE_COORD_ARRAY);glTexCoordPointer(2,GL_FLOAT,0,uv);
    glColor4f(1,0,1,1);glDrawArrays(GL_TRIANGLES,0,6);expect(40,20,255,0,255);
    glDisable(GL_TEXTURE_2D);glDisableClientState(GL_TEXTURE_COORD_ARRAY);

    glVertexPointer(3,GL_FLOAT,0,triangle);GLuint list=glGenLists(1);glNewList(list,GL_COMPILE);glColor4f(1,1,0,1);glDrawArrays(GL_TRIANGLES,0,3);glEndList();
    glColor4f(0,0,0,1);glCallList(list);expect(10,53,255,255,0);

    // Match GameRenderer::setupGuiScreen: a top-left orthographic projection,
    // CCW front faces and back-face culling must not discard the menu quad.
    glMatrixMode(GL_PROJECTION);glLoadIdentity();glOrthof(0,64,64,0,2000,3000);
    glMatrixMode(GL_MODELVIEW);glLoadIdentity();glTranslatef(0,0,-2000);
    glDisable(GL_TEXTURE_2D);glDisable(GL_LIGHTING);glDisable(GL_BLEND);glDisable(GL_ALPHA_TEST);glDisable(GL_FOG);glDisable(GL_DEPTH_TEST);
    glEnable(GL_CULL_FACE);glFrontFace(GL_CCW);glCullFace(GL_BACK);
    glClearColor(0,0,0,1);glClear(GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT);
    static const float guiQuad[]={0,64,0,64,64,0,64,0,0,0,64,0,64,0,0,0,0,0};
    glVertexPointer(3,GL_FLOAT,0,guiQuad);glColor4f(1,0,0,1);glDrawArrays(GL_TRIANGLES,0,6);
    expect(32,32,255,0,0);

    std::vector<uint8_t> output(64 * 64 * 4);
    CHECK(WatchGLEndFrame(output.data(), (int)output.size()) == 1);
    for(size_t i = 3; i < output.size(); i += 4) CHECK(output[i] == 255);

    std::puts("software renderer tests: PASS");
    WatchGLDestroyContext();
    return 0;
}
