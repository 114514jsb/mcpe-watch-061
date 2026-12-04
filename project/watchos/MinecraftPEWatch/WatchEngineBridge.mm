#import "WatchEngineBridge.h"
#import <AVFoundation/AVFoundation.h>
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

NSNotificationName const MCPEWatchDialogNotification = @"MCPEWatchDialogNotification";
NSNotificationName const MCPEWatchStateNotification = @"MCPEWatchStateNotification";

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
        if (error) *error = [NSError errorWithDomain:@"MCPEWatch" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Metal 渲染器初始化失败"}];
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

- (CGImageRef)updateAndRender {
    if (!_running || !_engine.app) return nullptr;
    @autoreleasepool {
        static uint64_t diagnosticFrame = 0;
        BOOL shouldLog = diagnosticFrame < 3 || diagnosticFrame % 30 == 0;
        NSTimeInterval started = NSDate.timeIntervalSinceReferenceDate;
        if (shouldLog) NSLog(@"MCPE_RENDER frame=%llu before update screen=%d", (unsigned long long)diagnosticFrame, _engine.app->screen != nullptr);
        WatchGLBeginFrame();
        _engine.app->update();
        WatchGLStage("final");
        if (shouldLog) NSLog(@"MCPE_RENDER frame=%llu after update elapsed=%.3f", (unsigned long long)diagnosticFrame, NSDate.timeIntervalSinceReferenceDate - started);
        if (!WatchGLEndFrame(_engine.pixels.data(), (int)_engine.pixels.size())) {
            NSLog(@"MCPE_RENDER framebuffer copy failed");
            return nullptr;
        }
        if (shouldLog) {
            NSUInteger nonBlack = 0;
            NSUInteger luminance = 0;
            for (size_t i = 0; i < _engine.pixels.size(); i += 4) {
                NSUInteger value = _engine.pixels[i] + _engine.pixels[i + 1] + _engine.pixels[i + 2];
                luminance += value;
                if (value != 0) nonBlack++;
            }
            NSLog(@"MCPE_RENDER frame=%llu pixels=%lu nonBlack=%lu luminance=%lu invalidVertexReads=%llu", (unsigned long long)diagnosticFrame, (unsigned long)(_engine.pixels.size() / 4), (unsigned long)nonBlack, (unsigned long)luminance, (unsigned long long)WatchGLInvalidVertexReads());
        }
        diagnosticFrame++;
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        NSData* data = [NSData dataWithBytes:_engine.pixels.data() length:_engine.pixels.size()];
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        CGImageRef image = CGImageCreate(_renderWidth, _renderHeight, 8, 32, _renderWidth * 4,
            colorSpace, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider,
            nullptr, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(provider);
        CGColorSpaceRelease(colorSpace);
        return image;
    }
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
