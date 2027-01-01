import SwiftUI

@main
struct SimPleviewPadApp: App {
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            LibraryView()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            Task { await WebDAVUploadQueue.shared.restoreConnection() }
        }
    }
}
