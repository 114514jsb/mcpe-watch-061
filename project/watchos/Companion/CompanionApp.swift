import SwiftUI

@main
struct MCPECompanionApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(systemName: "applewatch")
                    .font(.system(size: 52))
                Text("MCPE Watch")
                    .font(.title2)
                Text("Apple Watch Companion")
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
    }
}
