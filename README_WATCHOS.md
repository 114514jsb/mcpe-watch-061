# MCPE 0.6.1 — Apple Watch / watchOS 移植工程

基于 [Kolyah35/minecraft-pe-0.6.1](https://gitea.sffempire.ru/Kolyah35/minecraft-pe-0.6.1) 制作的原生 watchOS App 源码工程。

**当前交付包含完整工作树、watchOS/iPhone Companion Xcode 工程、测试工具，以及已通过 GitHub Actions macOS/Xcode 编译和链接的未签名 `.app` / IPA。** Companion IPA 由空白 iPhone 宿主和内嵌的完整手表 App 组成。所有 IPA 均没有 Apple 代码签名和 provisioning profile，不能直接安装到设备。已修复 AVAudioEngine 启动异常、缺失生物群系纹理导致的崩溃，以及 GUI 三角形被错误剔除造成的黑屏；已通过 45 秒 watchOS 模拟器启动和可见画面烟测，完整交互和真机验收仍未完成。

目标设备：Apple Watch Series 6 或更新机型，watchOS 10 或更新版本。工程按保留生存/创造、声音、存档与 RakNet 联机的完整功能目标配置，没有使用 `NO_SOUND`、`NO_NETWORK` 或 `DEMO_MODE` 关闭功能。

## 移植结构

- 保留上游 C++ 世界生成、方块、实体、生存/创造、触控界面和 RakNet 网络代码。
- 使用独立 SwiftUI `@main` App，不依赖 UIKit、iPhone 宿主 App 或远程投屏。
- 新增纯 C++ CPU 软件光栅化器，模拟原引擎使用的 OpenGL ES 1 接口，输出 RGBA 帧给 SwiftUI `Image`。
- 使用 `DragGesture` 处理菜单、挖掘和视角；独立方向键与跳跃键注入原引擎输入队列；数码表冠控制转向。
- 新增 Foundation/CoreGraphics/ImageIO 资源与纹理加载、`NSUserDefaults` 设置、Documents 存档和 WatchKit 触觉反馈。
- 保留原 OpenAL 声音调用，通过兼容层映射到 AVAudioEngine/AVAudioPlayerNode；统一重采样到 44.1 kHz 双声道浮点 PCM。
- 使用 SwiftUI 对话框完成创建世界、世界名/种子、生存或创造、聊天、重命名和设置。

watchOS 不支持本移植最初考虑过的 Metal 路线，因此最终工程不使用 Metal、SpriteKit、EAGL、UITouch、OpenGLES framework 或系统 OpenAL framework。

## iPhone Companion IPA

`MCPEWatchCompanion-unsigned.ipa` 是空 iPhone 宿主携带完整 watchOS App 的 Companion 包，iPhone 上不运行 MC。云编译选择 `MCPECompanion` scheme，iPhone 宿主只编译一个 SwiftUI 页面，并通过 `Embed Watch Content` 构建阶段嵌入手表 App。

包结构：

```text
Payload/MCPECompanion.app
├── MCPECompanion                  # iOS arm64 空宿主
├── Info.plist                     # com.mcpe.watch061，iOS 17+
└── Watch/MCPEWatch.app
    ├── MCPEWatch                  # watchOS arm64_32 + arm64
    ├── Info.plist                 # com.mcpe.watch061.watchkitapp，watchOS 10+
    └── 原游戏资源与 108 个 m4a 音效
```

手表 Info.plist 的 `WKCompanionAppBundleIdentifier` 已设置为 `com.mcpe.watch061`，与 iPhone 宿主一致；手表 Bundle ID 是宿主子级 `com.mcpe.watch061.watchkitapp`，符合 iSideload 等工具的层级校验。正式安装前必须按 Apple 的签名规则同时正确处理宿主与内嵌 watchOS App；只签名外层 iPhone App 不等于完成手表 App 签名。

## 在 Mac 上构建

1. 将整个源码目录复制到 Mac，不要只复制 `project/watchos`，因为工程引用上级目录中的原引擎和资源。

2. 安装包含 watchOS 10+ SDK 的 Xcode，并打开：

   `project/watchos/MCPEWatch.xcodeproj`

3. 选择 `MCPECompanion` scheme 构建 Companion，或选择 `MCPEWatch` scheme 构建独立手表 App。在 target 的 **Signing & Capabilities** 中选择自己的开发团队；若团队下 bundle id 冲突，同时修改宿主和 Watch 标识，并保持 `宿主ID` 与 `宿主ID.watchkitapp` 的父子层级。

4. 选择 Apple Watch Series 6+ 模拟器，或与已配对 iPhone 连接的真机，然后 Build / Run。真机需要正常完成 Apple 代码签名与设备信任。

5. 也可用命令行先做无签名编译检查：

   ```sh
   xcodebuild \
     -project project/watchos/MCPEWatch.xcodeproj \
     -scheme MCPEWatch \
     -configuration Release \
     -destination 'generic/platform=watchOS' \
     CODE_SIGNING_ALLOWED=NO \
     build
   ```

模拟器可把 `generic/platform=watchOS` 换成 `generic/platform=watchOS Simulator`。

**GitHub Actions 已使用 macOS、Xcode 16.4 和 watchOS 11.5 SDK 成功完成 Release 编译与链接，部署目标为 watchOS 10.0。编译成功不等于模拟器或真机运行已经通过。**

## 操作

- 游戏画面：点击执行原 MCPE 触控操作，拖动控制挖掘或视角。
- 屏幕方向键：移动；右侧 `跳`：跳跃。方向键使用单独 pointer id，目标是允许移动与视角操作并行。
- 数码表冠：左右转向。
- 菜单：直接使用原引擎触控菜单。
- 世界创建、聊天、重命名和设置：由 watchOS 原生文本输入及表单承载。
- 联机：保留 0.6.1 协议与 RakNet 源码，只应尝试兼容该旧版本协议的世界/服务端；不要假定能连接现行 Minecraft 服务端。

## 已完成的验证

在 Windows 上使用 Zig C++14 工具链实际编译并运行：

- Release 优化构建：软件渲染器测试通过。
- Debug 构建：软件渲染器测试通过。
- 覆盖清屏与像素回读、基础三角形、VBO、纹理颜色调制和 display list。
- 工程静态验证通过：364 个编译源文件、191 个游戏资源、所有引用路径存在。
- 72 个声明的 GL 接口均找到实现。
- `MCPEWatch` target 的 SDK 为 watchOS，部署版本为 10.0。
- 目标链接 AVFoundation、Foundation、CoreGraphics、WatchKit 和 ImageIO；没有把 Metal、SpriteKit、UIKit、OpenGLES、OpenAL 或 AudioToolbox framework 链入该 target。

macOS 云编译产物另已完成以下检查：

- Release 全量编译与链接成功，生成 `MCPEWatch-unsigned-app.zip` 和 `MCPEWatch-unsigned.ipa`。
- `MCPECompanion` scheme 也已全量编译成功，生成 `MCPEWatchCompanion-unsigned-app.zip` 和 `MCPEWatchCompanion-unsigned.ipa`。
- Companion IPA 已验证外层为 iOS 17+ arm64 宿主，内嵌 `Watch/MCPEWatch.app` 为 watchOS 10+ arm64_32 + arm64，且 Companion Bundle ID 匹配。
- watchOS 模拟器已实际安装并启动 Debug App，持续运行 45 秒未退出，并在第 15/45 秒截图确认用户名菜单真实可见；41,701 个像素中 39,592 个为非黑像素。工作流会自动拒绝“进程存活但所有帧全黑”的假通过。
- 已修复 AVAudioEngine 空图启动异常、`foliagecolor.png` / `grasscolor.png` 缺失崩溃，以及翻转屏幕坐标后正反面绕序判断错误造成的 GUI 黑屏；软件渲染器已加入对应的游戏 GUI 投影回归测试。
- Watch IPA 的 `DTPlatformName` 为 `watchos`，`MinimumOSVersion` 为 `10.0`，当前工程 Bundle ID 为 `com.mcpe.watch061.watchkitapp`。
- 主 Mach-O 可执行文件为 5,730,384 字节，含 `arm64_32` 与 `arm64` 两个设备架构切片。
- 包内有 108 个原游戏 m4a 音效文件。
- 未包含 `_CodeSignature`，明确属于未签名开发构建，不能冒充可安装签名包。

验证结果见 `project/watchos/validation_report.json`。

在 Windows 上重新运行：

```powershell
py -m pip install pbxproj ziglang
pwsh -NoProfile -File project/watchos/run_tests.ps1
```

只重新生成工程：

```powershell
py -m pip install pbxproj
python project/watchos/generate_watchos_project.py
```

打开 Xcode 不需要安装这两个 Python 包；它们只供生成器和验证器使用。

## 主要文件

- `src/client/renderer/gles.h`：新增 `PLATFORM_WATCHOS` 的本地 GL 头文件分支。
- `project/watchos/MinecraftPEWatch/Renderer/WatchGLSoftware.cpp`：CPU 软件 OpenGL ES 1 子集。
- `project/watchos/MinecraftPEWatch/AppPlatform_watchOS.mm`：资源、纹理、设置、存档和对话框平台层。
- `project/watchos/MinecraftPEWatch/WatchEngineBridge.mm`：NinecraftApp 生命周期、帧生成和输入桥接。
- `project/watchos/MinecraftPEWatch/WatchGameController.swift`：30 FPS Timer 与 SwiftUI 状态。
- `project/watchos/MinecraftPEWatch/WatchGameView.swift`：游戏画面、方向键、表冠和原生对话框。
- `project/watchos/MinecraftPEWatch/Audio/WatchOpenAL.mm`：OpenAL 子集到 AVFAudio 的兼容后端。
- `project/watchos/tests/SoftwareRendererTests.cpp`：可独立运行的软件渲染器测试。
- `project/watchos/generate_watchos_project.py`：Xcode 工程生成器。
- `project/watchos/validate_watchos_project.py`：静态完整性检查。

## 尚未验收的项目

- Series 6+ 真机启动、长期运行、存档重载和性能/功耗；模拟器的菜单交互、世界创建和存档也尚未完整验收。
- 完整世界、实体、字体、雾、光照、半透明和 display list 组合的渲染正确性。
- 两个 SwiftUI 手势区域在真机上的并发表现、D-pad 坐标、菜单命中与 30 FPS 可达性。
- AVAudioEngine 后端的实际出声、循环、音高、空间衰减以及音频会话切换。
- RakNet UDP 在 watchOS 沙盒和真实局域网中的发现、连接与稳定性。

因此当前产物是**已经通过 macOS/Xcode 编译链接、但仍未签名且未完成运行验收的 watchOS 开发构建**，不是已证明可玩的最终手表安装包。

## 来源与版权

原项目及其中游戏代码、名称和素材的权利归各自权利人。本移植没有附带官方 Minecraft 安装包，也不代表 Mojang/Microsoft 官方产品。继续分发前请自行确认上游代码和游戏素材的授权条件。
