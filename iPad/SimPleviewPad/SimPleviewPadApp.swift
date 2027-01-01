import SwiftUI

@main
struct SimPleviewPadApp: App {
    @Environment(\.scenePhase) private var scenePhase
    // 多个窗口可以同时浏览同一份历史。它们共用记录，避免各自的旧列表覆盖别的窗口的移除操作。
    @StateObject private var recentPDFs = RecentPDFStore()
    @ObservedObject private var archive = PadRecordArchive.shared

    var body: some Scene {
        WindowGroup {
            LibraryView(recentPDFs: recentPDFs)
        }
        .onChange(of: archive.restoreRevision) { recentPDFs.restoreArchive() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            Task { await WebDAVUploadQueue.shared.restoreConnection() }
        }
    }
}
