#ifndef APPPLATFORM_WATCHOS_H
#define APPPLATFORM_WATCHOS_H

#include "AppPlatform.h"
#include <string>

@class WatchEngineBridge;

class AppPlatform_watchOS final : public AppPlatform {
public:
    explicit AppPlatform_watchOS(WatchEngineBridge* bridge, int width, int height);
    ~AppPlatform_watchOS() override = default;

    void showDialog(int dialogId) override;
    int getUserInputStatus() override;
    StringVector getUserInput() override;
    TextureData loadTexture(const std::string& filename, bool textureFolder) override;
    BinaryBlob readAssetFile(const std::string& filename) override;
    std::string getDateString(int seconds) override;
    int getScreenWidth() override;
    int getScreenHeight() override;
    float getPixelsPerMillimeter() override;
    bool isNetworkEnabled(bool onlyWifiAllowed) override;
    StringVector getOptionStrings() override;
    bool isPowerVR() override;
    bool isSuperFast() override;
    bool supportsTouchscreen() override;
    bool isTouchscreen();
    void vibrate(int milliseconds) override;
    void showKeyboard() override;
    void hideKeyboard() override;

private:
    WatchEngineBridge* _bridge;
    int _width;
    int _height;
};

#endif
