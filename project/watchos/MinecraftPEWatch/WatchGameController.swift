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
    private var dialogObserver: NSObjectProtocol?
    private var dragging = false
    private var frameDurations: [Double] = []
    private let frameLogging = ProcessInfo.processInfo.arguments.contains("-MCPEAutoWorld")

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
            // A frame loop instead of a 30 Hz Timer. The Timer fired every 33 ms no matter how long
            // the previous frame took, so a slow frame left work queued behind it and the whole
            // watch fell further and further behind: that is the stutter. Here the next frame is
            // only started once the previous one has finished, and the remaining time up to 33 ms is
            // spent sleeping, so the loop can never build a backlog.
            Task { @MainActor [weak self] in
                await self?.frameLoop()
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func frameLoop() async {
        let period = 1.0 / 30.0
        while bridge.running {
            // The frame loop keeps ticking while a sheet is up: the game's clock is driven by the
            // same call, and stopping it would make the world jump forward when the sheet closes.
            // The scene behind a modal sheet costs no rasterisation because the host view is not on
            // screen; what is left is the GL translation, which the stage log measures separately.
            let started = CFAbsoluteTimeGetCurrent()
            renderFrame()
            recordFrameDuration(CFAbsoluteTimeGetCurrent() - started)
            let remaining = max(0, period - (CFAbsoluteTimeGetCurrent() - started))
            // Task.sleep yields the main actor, so touches, the sheet and the crown keep working.
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
        }
    }

    /// Frame time is the number that decides whether the game feels smooth, so the smoke run logs
    /// it: average, worst case and the share of frames that missed the 30 Hz budget. `drawSeconds`
    /// in the renderer's own stage log covers the GL translation only.
    private func recordFrameDuration(_ seconds: Double) {
        guard frameLogging else { return }
        frameDurations.append(seconds)
        guard frameDurations.count >= 60 else { return }
        let sorted = frameDurations.sorted()
        let slow = frameDurations.filter { $0 > 1.0 / 30.0 }.count
        NSLog("MCPE_FPS frames=%d avg=%.2fms p50=%.2fms p95=%.2fms slow=%d/%d",
              frameDurations.count,
              frameDurations.reduce(0, +) / Double(frameDurations.count) * 1000,
              sorted[sorted.count / 2] * 1000,
              sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))] * 1000,
              slow, frameDurations.count)
        frameDurations.removeAll(keepingCapacity: true)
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

    func crownChanged(_ delta: Double) {
        bridge.sendCrownDelta(Float(delta))
    }

    func finishDialog(_ id: Int, values: [String], accepted: Bool) {
        // The sheet's onDisappear also reports a dismissal; whichever runs second must not send a
        // second answer to the game, since the game has already left the screen by then.
        guard activeDialog != nil else { return }
        if id == 2, accepted, let text = values.first {
            bridge.sendText(text, submit: true)
        }
        if id == 3 { bridge.applyWatchOptions() }
        bridge.completeDialog(withValues: values, status: Int32(accepted ? 1 : 0))
        // Cleared last: the game reads the dialog result on its next frame, which is the frame the
        // loop resumes rendering on.
        activeDialog = nil
    }
}
