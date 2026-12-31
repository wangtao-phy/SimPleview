import AppKit
import Combine

/// 工具栏和设置共用一份位置偏好。切换目录只改变后续读取和导入的目标。
@MainActor
final class SignatureFolderSettings: ObservableObject {
    static let shared = SignatureFolderSettings()

    @Published private(set) var folder: SignatureFolder
    private let defaultFolder: SignatureFolder
    private let defaults: UserDefaults
    private let key = "signatureFolderLocation"

    init(defaults: UserDefaults = .standard, defaultURL: URL = SignatureFolder.defaultURL) {
        self.defaults = defaults
        defaultFolder = SignatureFolder(path: defaultURL.standardizedFileURL.path)
        let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(SignatureFolder.self, from: $0) }
        folder = saved ?? defaultFolder
    }

    var isDefaultFolder: Bool { folder.path == defaultFolder.path }

    func setFolder(_ selectedDirectory: URL) async throws {
        let authorized = try await SignatureLibrary.shared.authorize(selectedDirectory)
        defaults.set(try JSONEncoder().encode(authorized), forKey: key)
        folder = authorized
    }

    func restoreDefault() {
        defaults.removeObject(forKey: key)
        folder = defaultFolder
    }

    func makeFolderPicker(prompt: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.directoryURL = folder.displayURL
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel
    }
}
