import SwiftUI

@main
struct WaTunnelApp: App {
    @StateObject private var bridge = EngineBridge()

    var body: some Scene {
        WindowGroup {
            ContentView(bridge: bridge)
                .preferredColorScheme(.dark)
        }
    }
}
