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
            let configuration = try? WebDAVKeychain.load()
            Task { await WebDAVUploadQueue.shared.use(configuration.map { WebDAVClient(configuration: $0) }) }
        }
    }
}
