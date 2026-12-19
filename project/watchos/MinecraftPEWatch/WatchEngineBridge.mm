#import "WatchEngineBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <SceneKit/SceneKit.h>
#include <vector>
#include <algorithm>
#include "AppPlatform_watchOS.h"
#include "App.h"
#include "NinecraftApp.h"
#include "Renderer/WatchGLRenderer.h"
#include "platform/input/Mouse.h"
#include "platform/input/Multitouch.h"
#include "platform/input/Controller.h"
#include "platform/input/Keyboard.h"
#include "client/player/LocalPlayer.h"
#include "client/gui/screens/ProgressScreen.h"
#include "world/level/LevelSettings.h"
#include "util/PerfTimer.h"

NSNotificationName const MCPEWatchDialogNotification = @"MCPEWatchDialogNotification";
NSNotificationName const MCPEWatchStateNotification = @"MCPEWatchStateNotification";

// Diagnostic only, and only under -MCPEAutoWorld: the game already brackets its tick, render and
// level sub-steps with PerfTimer; printing the shares every 30 frames shows whether a slow frame
// is spent in game logic or in rendering, which the renderer's own stage log cannot tell.
static void logPerformanceBreakdown(uint64_t frame, int frameCount, double avgUpdateMs) {
    NSLog(@"MCPE_PERF frame=%llu frames=%d avgUpdateMs=%.2f", (unsigned long long)frame, frameCount, avgUpdateMs);
    const char* paths[] = {"root", "root.tick"};
    for (int pathIndex = 0; pathIndex < 2; pathIndex++) {
        std::vector<PerfTimer::ResultField> entries = PerfTimer::getLog(paths[pathIndex]);
        for (const PerfTimer::ResultField& entry : entries) {
            if (entry.name == paths[pathIndex]) continue;
            NSLog(@"MCPE_PERF frame=%llu group=%s item=%s globalPct=%.1f localPct=%.1f approxMs=%.2f",
                  (unsigned long long)frame, paths[pathIndex], entry.name.c_str(),
                  entry.globalPercentage, entry.percentage,
                  entry.globalPercentage * 0.01 * avgUpdateMs);
        }
    }
}

namespace {
struct EngineState {
    NinecraftApp* app = nullptr;
    AppPlatform_watchOS* platform = nullptr;
    AppContext context{};
    std::vector<uint8_t> pixels;
};
}

@interface WatchEngineBridge() {
    EngineState _engine;
}
@end

@implementation WatchEngineBridge

- (BOOL)startWithWidth:(int)width height:(int)height error:(NSError**)error {
    if (_running) return YES;
    NSLog(@"MCPE_RENDER start width=%d height=%d", width, height);
    if (!WatchGLCreateContext(width, height)) {
        if (error) *error = [NSError errorWithDomain:@"MCPEWatch" code:1 userInfo:@{NSLocalizedDescriptionKey: @"SpriteKit / SceneKit GPU 渲染器初始化失败"}];
        return NO;
    }
    _renderWidth = width;
    _renderHeight = height;
    _engine.pixels.resize((size_t)width * height * 4);
    _engine.platform = new AppPlatform_watchOS(self, width, height);
    _engine.context.platform = _engine.platform;
    _engine.context.doRender = false;
    _engine.app = new NinecraftApp();
    NSArray<NSString*>* documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSArray<NSString*>* caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    _engine.app->externalStoragePath = documents.firstObject.UTF8String ?: "";
    _engine.app->externalCacheStoragePath = caches.firstObject.UTF8String ?: "";
    [NSUserDefaults.standardUserDefaults registerDefaults:@{
        @"ctrl_usetouchscreen": @YES,
        @"ctrl_usetouchjoypad": @YES,
        @"gfx_guiscale": @0,
        @"mp_username": @"WatchPlayer"
    }];
    WatchGLBeginFrame();
    NSLog(@"MCPE_RENDER before App::init");
    _engine.app->App::init(_engine.context);
    NSLog(@"MCPE_RENDER after App::init");
    BOOL autoWorld = [NSProcessInfo.processInfo.arguments containsObject:@"-MCPEAutoWorld"];
    NSArray<NSString*>* arguments = NSProcessInfo.processInfo.arguments;
    NSUInteger alphaIndex = [arguments indexOfObject:@"-MCPEAlphaTest"];
    NSString* alphaMode = (alphaIndex != NSNotFound && alphaIndex + 1 < arguments.count) ? arguments[alphaIndex + 1] : @"modifier";
    WatchGLSetAlphaTestMode([alphaMode isEqualToString:@"blend"] ? 0 : 1);
    NSLog(@"MCPE_RENDER alphaTest=%@", alphaMode);
    NSUInteger bandIndex = [arguments indexOfObject:@"-MCPEBands"];
    NSString* bandList = (bandIndex != NSNotFound && bandIndex + 1 < arguments.count) ? arguments[bandIndex + 1] : @"all";
    int bandMask = 0;
    if ([bandList isEqualToString:@"all"]) bandMask = 0xFF;
    else {
        if ([bandList containsString:@"world"]) bandMask |= 1;
        if ([bandList containsString:@"hand"]) bandMask |= 2;
        if ([bandList containsString:@"hud"]) bandMask |= 4;
    }
    WatchGLSetBandMask(bandMask);
    NSLog(@"MCPE_RENDER bands=%@ mask=%d", bandList, bandMask);
    NSUInteger vertexIndex = [arguments indexOfObject:@"-MCPEVertex"];
    NSString* vertexMode = (vertexIndex != NSNotFound && vertexIndex + 1 < arguments.count) ? arguments[vertexIndex + 1] : @"gpu";
    WatchGLSetVertexMode([vertexMode isEqualToString:@"cpu"] ? 0 : 1);
    NSLog(@"MCPE_RENDER vertex=%@", vertexMode);
    if (autoWorld) {
        WatchGLSetStageDiagnostics(1);
        _engine.app->options.set(OPTIONS_FIRST_LAUNCH, 0);
    }
    _engine.app->setSize(width, height);
    if (autoWorld) {
        NSLog(@"MCPE_SMOKE creating local world");
        _engine.app->selectLevel("watch-smoke", "Watch Smoke", LevelSettings::None());
        _engine.app->hostMultiplayer();
        _engine.app->setScreen(new ProgressScreen());
    }
    _userInputStatus = -1;
    _userInput = @[];
    _running = YES;
    [self setAudioEnabled:YES];
    NSLog(@"MCPE_RENDER start finished");
    [[NSNotificationCenter defaultCenter] postNotificationName:MCPEWatchStateNotification object:nil];
    return YES;
}

- (void)stop {
    if (!_running && !_engine.app) return;
    _running = NO;
    [self setAudioEnabled:NO];
    delete _engine.app;
    _engine.app = nullptr;
    delete _engine.platform;
    _engine.platform = nullptr;
    WatchGLDestroyContext();
    [[NSNotificationCenter defaultCenter] postNotificationName:MCPEWatchStateNotification object:nil];
}

- (SCNScene*)updateAndRenderScene {
    if (!_running || !_engine.app) return nil;
    @autoreleasepool {
        static uint64_t diagnosticFrame = 0;
        BOOL shouldLog = diagnosticFrame < 3 || diagnosticFrame % 30 == 0;
        NSTimeInterval started = NSDate.timeIntervalSinceReferenceDate;
        if (shouldLog) NSLog(@"MCPE_RENDER frame=%llu before update screen=%d", (unsigned long long)diagnosticFrame, _engine.app->screen != nullptr);
        static BOOL perfProbe = [NSProcessInfo.processInfo.arguments containsObject:@"-MCPEAutoWorld"];
        static int perfFrames = 0;
        static double perfUpdateSeconds = 0;
        if (perfProbe && diagnosticFrame == 60) {
            // Start the breakdown only once world generation is over: the generating tick returns
            // early with timers still pushed, and the timers themselves cost real time.
            PerfTimer::keepEnabled = true;
            PerfTimer::enabled = true;
            PerfTimer::reset();
            perfFrames = 0;
            perfUpdateSeconds = 0;
        }
        WatchGLBeginFrame();
        _engine.app->update();
        // Hide whatever this frame did not draw before the host can look at the scene.
        WatchGLFinishFrame();
        WatchGLStage("final");
        if (perfProbe && diagnosticFrame >= 60) {
            perfFrames++;
            perfUpdateSeconds += NSDate.timeIntervalSinceReferenceDate - started;
            if (perfFrames >= 30) {
                logPerformanceBreakdown(diagnosticFrame, perfFrames, perfUpdateSeconds / perfFrames * 1000.0);
                PerfTimer::reset();
                perfFrames = 0;
                perfUpdateSeconds = 0;
            }
        }
        if (shouldLog) NSLog(@"MCPE_RENDER frame=%llu after update elapsed=%.3f invalidVertexReads=%llu", (unsigned long long)diagnosticFrame, NSDate.timeIntervalSinceReferenceDate - started, (unsigned long long)WatchGLInvalidVertexReads());
        SCNScene* scene = (__bridge SCNScene*)WatchGLGetScene();
        diagnosticFrame++;
        return scene;
    }
}

- (SCNNode*)cameraNode {
    return (__bridge SCNNode*)WatchGLGetCamera();
}

- (void)sendTouchPhase:(int)phase x:(float)x y:(float)y pointer:(int)pointer {
    if (!_running || pointer < 0 || pointer >= Multitouch::MAX_POINTERS) return;
    short sx = (short)std::max(0.0f, std::min((float)_renderWidth, x));
    short sy = (short)std::max(0.0f, std::min((float)_renderHeight, y));
    if (phase == 0) {
        Mouse::feed(MouseAction::ACTION_LEFT, MouseAction::DATA_DOWN, sx, sy);
        Multitouch::feed(MouseAction::ACTION_LEFT, MouseAction::DATA_DOWN, sx, sy, pointer);
    } else if (phase == 1) {
        Mouse::feed(MouseAction::ACTION_MOVE, 0, sx, sy);
        Multitouch::feed(MouseAction::ACTION_MOVE, 0, sx, sy, pointer);
    } else {
        Mouse::feed(MouseAction::ACTION_LEFT, MouseAction::DATA_UP, sx, sy);
        Multitouch::feed(MouseAction::ACTION_LEFT, MouseAction::DATA_UP, sx, sy, pointer);
    }
}

- (void)sendCrownDelta:(float)delta {
    if (_engine.app && _engine.app->player) _engine.app->player->turn(delta * 0.35f, 0);
}

- (BOOL)inGame {
    return _engine.app && _engine.app->level != nullptr;
}

- (void)sendBack {
    if (!_engine.app) return;
    _engine.app->handleBack(true);
    _engine.app->handleBack(false);
}

- (void)sendText:(NSString*)text submit:(BOOL)submit {
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < 128) Keyboard::feedText((char)c);
    }
    if (submit) {
        Keyboard::feed(Keyboard::KEY_RETURN, KeyboardAction::KEYDOWN);
        Keyboard::feed(Keyboard::KEY_RETURN, KeyboardAction::KEYUP);
    }
}

- (void)completeDialogWithValues:(NSArray<NSString*>*)values status:(int)status {
    _userInput = [values copy];
    _userInputStatus = status;
}

- (void)setAudioEnabled:(BOOL)enabled {
    if (!_engine.app) return;
    AVAudioSession* session = AVAudioSession.sharedInstance;
    [session setCategory:AVAudioSessionCategoryAmbient error:nil];
    [session setActive:enabled error:nil];
    if (enabled) _engine.app->audioEngineOn();
    else _engine.app->audioEngineOff();
}

- (void)applyWatchOptions {
    if (!_engine.app) return;
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    auto& options = _engine.app->options;
    options.set(OPTIONS_USERNAME, std::string([defaults stringForKey:@"mp_username"].UTF8String ?: "WatchPlayer"));
    options.set(OPTIONS_FANCY_GRAPHICS, [defaults boolForKey:@"gfx_fancygraphics"] ? 1 : 0);
    options.set(OPTIONS_VIEW_BOBBING, [defaults boolForKey:@"gfx_viewbobbing"] ? 1 : 0);
    options.set(OPTIONS_IS_JOY_TOUCH_AREA, [defaults boolForKey:@"ctrl_usetouchjoypad"] ? 1 : 0);
    options.set(OPTIONS_IS_LEFT_HANDED, [defaults boolForKey:@"ctrl_islefthanded"] ? 1 : 0);
    options.set(OPTIONS_AUTOJUMP, [defaults boolForKey:@"ctrl_autojump"] ? 1 : 0);
    options.set(OPTIONS_SENSITIVITY, (float)[defaults doubleForKey:@"ctrl_sensitivity"]);
    options.set(OPTIONS_DIFFICULTY, (int)[defaults integerForKey:@"game_difficulty"]);
    options.save();
    _engine.app->reloadOptions();
}

- (void)dealloc {
    [self stop];
}
@end
