#import "AppPlatform_watchOS.h"
#import "WatchEngineBridge.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <WatchKit/WatchKit.h>
#include "client/gui/screens/DialogDefinitions.h"
#include "platform/log.h"

static NSString* MCPEWatchResourcePath(NSString* filename) {
    if (filename.length == 0) return nil;
    NSString* extension = filename.pathExtension;
    NSString* base = filename.stringByDeletingPathExtension.lastPathComponent;
    NSString* path = [[NSBundle mainBundle] pathForResource:base ofType:extension.length ? extension : nil];
    if (path) return path;
    NSString* wanted = filename.lastPathComponent;
    NSDirectoryEnumerator<NSString*>* enumerator = [[NSFileManager defaultManager] enumeratorAtPath:NSBundle.mainBundle.resourcePath];
    for (NSString* relative in enumerator) {
        if ([relative.lastPathComponent isEqualToString:wanted]) {
            return [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:relative];
        }
    }
    return nil;
}

static NSString* MCPEWatchResourceName(const std::string& source) {
    NSString* name = [NSString stringWithUTF8String:source.c_str()];
    return [name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"].lastPathComponent;
}

AppPlatform_watchOS::AppPlatform_watchOS(WatchEngineBridge* bridge, int width, int height)
    : _bridge(bridge), _width(width), _height(height) {
    std::srand((unsigned int)std::time(nullptr));
}

void AppPlatform_watchOS::showDialog(int dialogId) {
    [_bridge completeDialogWithValues:@[] status:-2];
    NSDictionary* info = @{@"dialogId": @(dialogId)};
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:MCPEWatchDialogNotification object:nil userInfo:info];
    });
}

int AppPlatform_watchOS::getUserInputStatus() { return _bridge.userInputStatus; }
StringVector AppPlatform_watchOS::getUserInput() {
    StringVector result;
    for (NSString* value in _bridge.userInput) result.emplace_back(value.UTF8String ?: "");
    return result;
}

TextureData AppPlatform_watchOS::loadTexture(const std::string& filename, bool) {
    TextureData out;
    NSString* path = MCPEWatchResourcePath(MCPEWatchResourceName(filename));
    NSData* data = path ? [NSData dataWithContentsOfFile:path] : nil;
    CGImageSourceRef source = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr) : nullptr;
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, nullptr) : nullptr;
    if (source) CFRelease(source);
    if (!image) {
        LOGI("watchOS texture not found: %s\n", filename.c_str());
        return out;
    }
    out.w = (int)CGImageGetWidth(image);
    out.h = (int)CGImageGetHeight(image);
    out.numBytes = out.w * out.h * 4;
    out.transparent = true;
    // Core Graphics can leave fully transparent pixels untouched for some
    // indexed/color-map PNGs. Uninitialized RGBA then becomes random colored
    // or opaque texels after alpha testing. Start from transparent black so
    // untouched texels are deterministic and genuinely transparent.
    out.data = new unsigned char[out.numBytes]();
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(out.data, out.w, out.h, 8, out.w * 4, colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextDrawImage(context, CGRectMake(0, 0, out.w, out.h), image);
    CGContextRelease(context);
    CGColorSpaceRelease(colorSpace);
    CGImageRelease(image);
    unsigned long long checksum = 0;
    for (int i = 0; i < out.numBytes; ++i) checksum = checksum * 131 + out.data[i];
    fprintf(stderr, "MCPE_TEXTURE_DECODE name=%s size=%dx%d checksum=%llu\n", filename.c_str(), out.w, out.h, checksum);
    return out;
}

BinaryBlob AppPlatform_watchOS::readAssetFile(const std::string& filename) {
    NSString* path = MCPEWatchResourcePath(MCPEWatchResourceName(filename));
    NSData* data = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (!data) return BinaryBlob();
    auto* bytes = new unsigned char[data.length];
    memcpy(bytes, data.bytes, data.length);
    return BinaryBlob(bytes, (unsigned int)data.length);
}

std::string AppPlatform_watchOS::getDateString(int seconds) {
    NSDate* date = [NSDate dateWithTimeIntervalSince1970:seconds];
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    return [formatter stringFromDate:date].UTF8String ?: "";
}

int AppPlatform_watchOS::getScreenWidth() { return _width; }
int AppPlatform_watchOS::getScreenHeight() { return _height; }
float AppPlatform_watchOS::getPixelsPerMillimeter() { return 8.0f; }
bool AppPlatform_watchOS::isNetworkEnabled(bool) { return true; }
bool AppPlatform_watchOS::isPowerVR() { return false; }
bool AppPlatform_watchOS::isSuperFast() { return true; }
bool AppPlatform_watchOS::supportsTouchscreen() { return true; }
bool AppPlatform_watchOS::isTouchscreen() { return true; }

StringVector AppPlatform_watchOS::getOptionStrings() {
    StringVector options;
    NSDictionary* values = NSUserDefaults.standardUserDefaults.dictionaryRepresentation;
    NSArray* prefixes = @[@"mp_", @"gfx_", @"ctrl_", @"feedback_", @"game_"];
    for (NSString* key in values) {
        for (NSString* prefix in prefixes) {
            if ([key hasPrefix:prefix]) {
                options.emplace_back(key.UTF8String);
                options.emplace_back([values[key] description].UTF8String ?: "");
                break;
            }
        }
    }
    return options;
}

void AppPlatform_watchOS::vibrate(int) {
    [[WKInterfaceDevice currentDevice] playHaptic:WKHapticTypeClick];
}
void AppPlatform_watchOS::showKeyboard() {
    showDialog(DialogDefinitions::DIALOG_NEW_CHAT_MESSAGE);
    AppPlatform::showKeyboard();
}
void AppPlatform_watchOS::hideKeyboard() { AppPlatform::hideKeyboard(); }
