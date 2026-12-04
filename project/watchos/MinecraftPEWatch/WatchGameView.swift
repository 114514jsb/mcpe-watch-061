import SwiftUI
import WatchKit
import SpriteKit
import SceneKit

struct WatchGameView: View {
    @StateObject private var controller = WatchGameController()
    @State private var crownValue = 0.0
    @State private var previousCrown = 0.0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()
                if let scene = controller.scene {
                    // WKInterfaceSCNScene is the SceneKit host Apple supports on watchOS. A
                    // SwiftUI SpriteView wrapping SK3DNode never presented geometry, which
                    // appeared as a black screen on device.
                    WatchSceneView(scene: scene, camera: controller.camera)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in controller.dragChanged(value.location, in: geometry.size) }
                                .onEnded { value in controller.dragEnded(value.location, in: geometry.size) }
                        )
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("正在启动 MCPE…").font(.footnote)
                    }
                }
                if controller.inGame {
                    VStack {
                        Spacer()
                        HStack {
                            WatchControlKey(symbol: "chevron.up", area: "up", controller: controller)
                                .padding(.leading, 34)
                            Spacer()
                        }
                        HStack(spacing: 0) {
                            WatchControlKey(symbol: "chevron.left", area: "left", controller: controller)
                            WatchControlKey(symbol: "arrow.up.circle", area: "jump", controller: controller)
                            WatchControlKey(symbol: "chevron.right", area: "right", controller: controller)
                            Spacer()
                        }
                        HStack {
                            WatchControlKey(symbol: "chevron.down", area: "down", controller: controller)
                                .padding(.leading, 34)
                            Spacer()
                        }
                    }
                    .padding(.leading, 4)
                    .padding(.bottom, 32)
                }
            }
            .focusable()
            .digitalCrownRotation($crownValue, from: -10000, through: 10000, by: 1, sensitivity: .medium)
            .onChange(of: crownValue) { _, value in
                controller.crownChanged(value - previousCrown)
                previousCrown = value
            }
        }
        .ignoresSafeArea()
        .onAppear {
            NSLog("MCPE_UI onAppear")
            controller.start()
            NSLog("MCPE_UI controller.start returned")
        }
        .sheet(item: $controller.activeDialog) { dialog in
            WatchDialogView(dialog: dialog, controller: controller)
        }
        .alert("无法启动 MCPE", isPresented: Binding(
            get: { controller.errorText != nil },
            set: { if !$0 { controller.errorText = nil } }
        )) {
            Button("关闭") { controller.errorText = nil }
        } message: {
            Text(controller.errorText ?? "")
        }
    }
}

private struct WatchControlKey: View {
    let symbol: String
    let area: String
    let controller: WatchGameController
    @State private var pressed = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .bold))
            .frame(width: 34, height: 34)
            .background(pressed ? Color.white.opacity(0.42) : Color.black.opacity(0.3))
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressed {
                            pressed = true
                            controller.control(area, pressed: true)
                        }
                    }
                    .onEnded { _ in
                        pressed = false
                        controller.control(area, pressed: false)
                    }
            )
            .opacity(0.72)
    }
}

private struct WatchDialogView: View {
    let dialog: WatchDialog
    let controller: WatchGameController
    @State private var name = "Watch World"
    @State private var seed = ""
    @State private var message = ""
    @State private var creative = false
    @AppStorage("mp_username") private var username = "WatchPlayer"
    @AppStorage("gfx_fancygraphics") private var fancyGraphics = true
    @AppStorage("gfx_viewbobbing") private var viewBobbing = true
    @AppStorage("ctrl_usetouchjoypad") private var touchJoypad = true
    @AppStorage("ctrl_islefthanded") private var leftHanded = false
    @AppStorage("ctrl_autojump") private var autoJump = true
    @AppStorage("ctrl_sensitivity") private var sensitivity = 0.5
    @AppStorage("game_difficulty") private var difficulty = 1

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    switch dialog.id {
                    case 1: createWorld
                    case 3: options
                    case 4: renameWorld
                    case 2: chat
                    default: Text("此对话框在该版本中不可用")
                    }
                }
                .padding(.horizontal, 4)
            }
            .navigationTitle(title)
        }
        .onDisappear {
            if controller.activeDialog?.id == dialog.id {
                controller.finishDialog(dialog.id, values: [], accepted: false)
            }
        }
    }

    private var title: String {
        switch dialog.id {
        case 1: return "新建世界"
        case 2: return "聊天"
        case 3: return "设置"
        case 4: return "重命名"
        default: return "MCPE"
        }
    }

    private var createWorld: some View {
        Group {
            TextField("世界名称", text: $name)
            TextField("种子（可留空）", text: $seed)
            Picker("模式", selection: $creative) {
                Text("创造").tag(true)
                Text("生存").tag(false)
            }
            .pickerStyle(.navigationLink)
            Button("创建") {
                controller.finishDialog(1, values: [name, seed, creative ? "creative" : "survival"], accepted: true)
            }
            Button("取消", role: .cancel) { controller.finishDialog(1, values: [], accepted: false) }
        }
    }

    private var renameWorld: some View {
        Group {
            TextField("世界名称", text: $name)
            Button("保存") { controller.finishDialog(4, values: [name], accepted: true) }
            Button("取消", role: .cancel) { controller.finishDialog(4, values: [], accepted: false) }
        }
    }

    private var chat: some View {
        Group {
            TextField("消息或命令", text: $message)
            Button("发送") { controller.finishDialog(2, values: [message], accepted: true) }
            Button("取消", role: .cancel) { controller.finishDialog(2, values: [], accepted: false) }
        }
    }

    private var options: some View {
        Group {
            TextField("玩家名", text: $username)
            Toggle("精细画面", isOn: $fancyGraphics)
            Toggle("视角摇晃", isOn: $viewBobbing)
            Toggle("触控方向盘", isOn: $touchJoypad)
            Toggle("左手模式", isOn: $leftHanded)
            Toggle("自动跳跃", isOn: $autoJump)
            Slider(value: $sensitivity, in: 0...1) { Text("视角灵敏度") }
            Picker("难度", selection: $difficulty) {
                Text("和平").tag(0)
                Text("简单").tag(1)
                Text("普通").tag(2)
                Text("困难").tag(3)
            }
            Button("完成") { controller.finishDialog(3, values: [], accepted: true) }
        }
    }
}
