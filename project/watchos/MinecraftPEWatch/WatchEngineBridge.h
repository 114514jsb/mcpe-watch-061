#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class SCNScene;
@class SCNNode;

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const MCPEWatchDialogNotification;
extern NSNotificationName const MCPEWatchStateNotification;

@interface WatchEngineBridge : NSObject
@property(nonatomic,readonly) int userInputStatus;
@property(nonatomic,readonly,copy) NSArray<NSString*>* userInput;
@property(nonatomic,readonly) int renderWidth;
@property(nonatomic,readonly) int renderHeight;
@property(nonatomic,readonly) BOOL running;
@property(nonatomic,readonly) BOOL inGame;

- (BOOL)startWithWidth:(int)width height:(int)height error:(NSError**)error;
- (void)stop;
- (nullable SCNScene*)updateAndRenderScene;
// The camera the host must use as its pointOfView. SceneKit draws the background without one,
// but no geometry, because nothing defines where the scene is viewed from.
- (nullable SCNNode*)cameraNode;
- (void)sendTouchPhase:(int)phase x:(float)x y:(float)y pointer:(int)pointer;
- (void)sendCrownDelta:(float)delta;
- (void)sendBack;
- (void)sendText:(NSString*)text submit:(BOOL)submit;
- (void)completeDialogWithValues:(NSArray<NSString*>*)values status:(int)status;
- (void)setAudioEnabled:(BOOL)enabled;
- (void)applyWatchOptions;
@end

NS_ASSUME_NONNULL_END
