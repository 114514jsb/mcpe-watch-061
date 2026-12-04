import SwiftUI
import WatchKit
import SpriteKit
import SceneKit

struct WatchDialog: Identifiable {
    let id: Int
}

/// Hosts the renderer's SceneKit scene in the SceneKit host Apple supports on watchOS.
/// WKInterfaceSCNScene is the documented path; SK3DNode inside a SwiftUI SpriteView never
/// presented geometry, which showed up as a black screen on device and a bare clear colour
/// in the simulator.
struct WatchSceneView: WKInterfaceObjectRepresentable {
    let scene: SCNScene?
    let camera: SCNNode?

    func makeWKInterfaceObject(context: Context) -> WKInterfaceSCNScene {
        let object = WKInterfaceSCNScene()
        object.preferredFramesPerSecond = 30
        object.antialiasingMode = .none
        object.autoenablesDefaultLighting = false
        object.scene = scene
        // Without a pointOfView SceneKit renders the background but no geometry.
        object.pointOfView = camera
        return object
    }

    func updateWKInterfaceObject(_ object: WKInterfaceSCNScene, context: Context) {
        if object.scene !== scene { object.scene = scene }
        if object.pointOfView !== camera { object.pointOfView = camera }
    }
}

@MainActor
final class WatchGameController: ObservableObject {
    let bridge = WatchEngineBridge()
    @Published var scene: SCNScene?
    /// The camera the host needs as its pointOfView. Created with the context, so it is read
    /// after start() rather than at init.
    private(set) var camera: SCNNode?
    @Published var activeDialog: WatchDialog?
    @Published var errorText: String?
    @Published var inGame = false
    private var timer: Timer?
    private var dialogObserver: NSObjectProtocol?
    private var dragging = false

    init() {
        dialogObserver = NotificationCenter.default.addObserver(forName: .MCPEWatchDialog, object: nil, queue: .main) { [weak self] note in
            guard let self, let id = note.userInfo?["dialogId"] as? Int else { return }
            Task { @MainActor in self.activeDialog = WatchDialog(id: id) }
        }
    }

    deinit {
        if let dialogObserver { NotificationCenter.default.removeObserver(dialogObserver) }
    }

    func start() {
        guard !bridge.running else { return }
        let bounds = WKInterfaceDevice.current().screenBounds
        let width = max(160, Int(bounds.width.rounded()))
        let height = max(190, Int(bounds.height.rounded()))
        do {
            try bridge.start(withWidth: Int32(width), height: Int32(height))
            camera = bridge.cameraNode()
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.renderFrame() }
            }
            timer.tolerance = 1.0 / 120.0
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func renderFrame() {
        guard let nextScene = bridge.updateAndRenderScene() else { return }
        // The renderer keeps one long-lived SCNScene and only swaps its contents per frame.
        // Reassigning the same object would still rebuild the host view, so only publish
        // when the scene instance actually changes.
        if scene !== nextScene { scene = nextScene }
        if inGame != bridge.inGame { inGame = bridge.inGame }
    }

    func dragChanged(_ location: CGPoint, in size: CGSize) {
        sendTouch(location: location, size: size, phase: dragging ? 1 : 0, pointer: 1)
        dragging = true
    }

    func dragEnded(_ location: CGPoint, in size: CGSize) {
        if dragging { sendTouch(location: location, size: size, phase: 2, pointer: 1) }
        dragging = false
    }

    private func sendTouch(location: CGPoint, size: CGSize, phase: Int, pointer: Int) {
        let x = Float(location.x / max(size.width, 1) * CGFloat(bridge.renderWidth))
        let y = Float(location.y / max(size.height, 1) * CGFloat(bridge.renderHeight))
        bridge.sendTouchPhase(Int32(phase), x: x, y: y, pointer: Int32(pointer))
    }

    func control(_ area: String, pressed: Bool) {
        let width = Float(bridge.renderWidth)
        let height = Float(bridge.renderHeight)
        let button = width * 0.11
        let baseX: Float = 8
        let baseY = -8 + height - 3 * button
        let centers: [String: (Float, Float)] = [
            "up": (baseX + 1.5 * button, baseY + 0.5 * button),
            "left": (baseX + 0.5 * button, baseY + 1.5 * button),
            "jump": (baseX + 1.5 * button, baseY + 1.5 * button),
            "right": (baseX + 2.5 * button, baseY + 1.5 * button),
            "down": (baseX + 1.5 * button, baseY + 2.5 * button)
        ]
        guard let point = centers[area] else { return }
        bridge.sendTouchPhase(pressed ? 0 : 2, x: point.0, y: point.1, pointer: 0)
    }

    func crownChanged(_ delta: Double) {
        bridge.sendCrownDelta(Float(delta))
    }

    func finishDialog(_ id: Int, values: [String], accepted: Bool) {
        if id == 2, accepted, let text = values.first {
            bridge.sendText(text, submit: true)
        }
        if id == 3 { bridge.applyWatchOptions() }
        bridge.completeDialog(withValues: values, status: Int32(accepted ? 1 : 0))
        activeDialog = nil
    }
}
