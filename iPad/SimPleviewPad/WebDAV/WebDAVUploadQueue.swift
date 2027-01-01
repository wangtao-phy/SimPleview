import Foundation
import CryptoKit

/// 本机落盘和网络上传独立。一个文件只保留最新待同步稿，以及尚未确认的在途稿。
actor WebDAVUploadQueue {
    static let shared = WebDAVUploadQueue(
        root: URL.applicationSupportDirectory.appendingPathComponent("WebDAVWrites", isDirectory: true),
        recovery: URL.documentsDirectory.appendingPathComponent("恢复的笔记", isDirectory: true)
    )

    struct Basis: Sendable {
        fileprivate let revision: UUID?
        fileprivate let serverVersion: WebDAVVersion?
    }

    enum Status: Equatable, Sendable {
        case synced, pending, uploading, blocked(String)
    }

    private struct Entry: Codable {
        let url: URL
        var expected: WebDAVVersion
        var latest: UUID
        var pending = true
        var inFlight: UUID?
        var failures = 0
        var readyAt = Date.now.addingTimeInterval(2)
        var blocked: String?
    }

    private let root: URL
    private let recovery: URL?
    private var client: WebDAVClient?
    private var worker: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var uploading: String?
    private var observers: [String: [UUID: AsyncStream<Status>.Continuation]] = [:]

    init(root: URL, recovery: URL? = nil) {
        self.root = root
        self.recovery = recovery
    }

    func restoreConnection() {
        // 激活应用时从后台队列读取钥匙串，避免首屏等待系统服务。
        let configuration = try? WebDAVKeychain.load()
        use(configuration.map { WebDAVClient(configuration: $0) })
    }

    /// 改密码可以继续同步同一账号的草稿；切换账号或移除连接立即停止旧队列。
    func use(_ newClient: WebDAVClient?) {
        let previous = client?.configuration, next = newClient?.configuration
        if previous?.root != next?.root || previous?.username != next?.username || previous?.password != next?.password {
            worker?.cancel()
        }
        client = newClient
        start()
    }

    func open(_ document: WebDAVDocument) async throws -> (Data, Basis) {
        let folder = try location(of: document)
        if let draft = try draft(in: folder) { return draft }
        let before = try load(in: folder)?.latest
        let remote = try await document.client.read(document.url)
        if let draft = try draft(in: folder) { return draft }
        return (remote.data, Basis(revision: before, serverVersion: remote.version))
    }

    /// 先原子写入不可变的 PDF，再原子提交小型记录。进程中断时旧稿仍可恢复。
    func stage(_ data: Data, for document: WebDAVDocument, following basis: Basis) throws -> Basis {
        let folder = try location(of: document)
        let previous = try load(in: folder)
        guard previous?.latest == basis.revision,
              let expected = basis.serverVersion ?? previous?.expected else {
            throw WebDAVFailure.conflict
        }
        let revision = UUID()
        var entry = Entry(url: document.url, expected: expected, latest: revision)
        if let previous, previous.pending {
            entry.inFlight = previous.inFlight
            entry.failures = previous.failures
            if previous.inFlight != nil || previous.failures > 0 { entry.readyAt = previous.readyAt }
            entry.blocked = previous.blocked
        }
        let file = pdf(revision, in: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        do { try store(entry, in: folder) }
        catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        if entry.blocked != nil { preserve(entry, in: folder) }
        trim(folder, keeping: entry)
        publish(entry, in: folder)
        start()
        return Basis(revision: revision, serverVersion: nil)
    }

    func retry(_ document: WebDAVDocument) throws {
        let folder = try location(of: document)
        guard var entry = try load(in: folder), entry.pending else { return }
        entry.blocked = nil
        entry.failures = 0
        entry.readyAt = .now
        try store(entry, in: folder)
        publish(entry, in: folder)
        start()
    }

    /// 离开应用时，用系统给的短时运行机会发送刚保存的稿件，保留断线退避。
    func finishPending(_ document: WebDAVDocument) async {
        guard let folder = try? location(of: document), var entry = try? load(in: folder),
              entry.pending, entry.blocked == nil else { return }
        if entry.failures == 0, entry.readyAt > .now {
            entry.readyAt = .now
            try? store(entry, in: folder)
        }
        start()
        await worker?.value
    }

    func statuses(for document: WebDAVDocument) throws -> AsyncStream<Status> {
        let folder = try location(of: document)
        let key = Self.queueKey(for: folder)
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Status.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(status(of: try load(in: folder), key: key))
        observers[key, default: [:]][id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id, key: key) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID, key: String) {
        observers[key]?[id] = nil
        if observers[key]?.isEmpty == true { observers[key] = nil }
    }

    private func status(of entry: Entry?, key: String) -> Status {
        guard let entry, entry.pending else { return .synced }
        if let blocked = entry.blocked { return .blocked(blocked) }
        return uploading == key ? .uploading : .pending
    }

    private func publish(_ entry: Entry, in folder: URL) {
        let key = Self.queueKey(for: folder)
        let value = status(of: entry, key: key)
        for observer in observers[key, default: [:]].values { observer.yield(value) }
    }

    private func start() {
        wake?.cancel()
        wake = nil
        guard worker == nil, client != nil else { return }
        worker = Task { [weak self] in await self?.process() }
    }

    /// 逐份同步，网络失败只延后当前文件，不影响其他文件或界面。
    private func process() async {
        defer {
            worker = nil
            if Task.isCancelled { start() }
        }
        while !Task.isCancelled, let client {
            let scope = root.appendingPathComponent(Self.account(client.configuration), isDirectory: true)
            let folders = (try? FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil)) ?? []
            let next = folders.compactMap { folder -> (URL, Entry)? in
                guard let entry = try? load(in: folder), entry.pending, entry.blocked == nil else { return nil }
                return (folder, entry)
            }.min { $0.1.readyAt < $1.1.readyAt }
            guard let (folder, entry) = next else { return }
            let delay = entry.readyAt.timeIntervalSinceNow
            if delay > 0 {
                schedule(after: delay)
                return
            }
            guard await upload(entry, in: folder, via: client) else { return }
        }
    }

    private func schedule(after delay: TimeInterval) {
        wake = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.start()
        }
    }

    private func upload(_ original: Entry, in folder: URL, via client: WebDAVClient) async -> Bool {
        // 响应丢失或进程退出时，先重试同一份在途稿，确认服务器是否已经写入它，
        // 然后再用确认后的版本号发送编辑期间生成的最新稿。
        let revision = original.inFlight ?? original.latest
        var attempt = original
        attempt.inFlight = revision
        do { try store(attempt, in: folder) } catch {
            schedule(after: 30)
            return false
        }
        uploading = Self.queueKey(for: folder)
        publish(attempt, in: folder)
        let result: Result<WebDAVVersion, Error>
        do { result = .success(try await client.put(pdf(revision, in: folder), at: attempt.url, expected: attempt.expected)) }
        catch { result = .failure(error) }
        uploading = nil
        guard var current = try? load(in: folder), current.inFlight == revision else { return false }
        switch result {
        case .success(let version):
            current.expected = version
            current.pending = current.latest != revision
            current.inFlight = nil
            current.failures = 0
            current.readyAt = .now
        case .failure(let error):
            if error is CancellationError || Task.isCancelled {
                publish(current, in: folder)
                return false
            }
            if Self.isRetryable(error) {
                let delays: [TimeInterval] = [5, 15, 45, 120, 300]
                let index = min(delays.count - 1, max(0, current.failures))
                current.readyAt = .now.addingTimeInterval(delays[index])
                current.failures = min(delays.count - 1, index + 1)
            } else {
                current.blocked = error.localizedDescription
            }
        }
        do {
            try store(current, in: folder)
            if current.blocked != nil { preserve(current, in: folder) }
            trim(folder, keeping: current)
            publish(current, in: folder)
            return true
        } catch {
            publish(attempt, in: folder)
            schedule(after: 30)
            return false
        }
    }

    private static func isRetryable(_ error: Error) -> Bool {
        switch error as? WebDAVFailure {
        case .connection?, .unconfirmed?, .locked?: true
        case .status(let status)?: status == 408 || status == 429 || (500..<600).contains(status)
        default: false
        }
    }

    private func draft(in folder: URL) throws -> (Data, Basis)? {
        guard let entry = try load(in: folder), entry.pending else { return nil }
        let data = try Data(contentsOf: pdf(entry.latest, in: folder), options: .mappedIfSafe)
        return (data, Basis(revision: entry.latest, serverVersion: nil))
    }

    private func location(of document: WebDAVDocument) throws -> URL {
        let account = Self.account(document.client.configuration)
        let path = try WebDAVPath.directoryKey(document.url)
        return root.appendingPathComponent(account, isDirectory: true)
            .appendingPathComponent(Self.key(path), isDirectory: true)
    }

    private static func account(_ config: WebDAVConfiguration) -> String {
        key(config.root.absoluteString + "\n" + config.username)
    }

    /// 目录枚举和拼接可能生成不同的文件 URL。账号与文件的两级哈希在两条路径上相同。
    private static func queueKey(for folder: URL) -> String {
        folder.deletingLastPathComponent().lastPathComponent + "/" + folder.lastPathComponent
    }

    private static func key(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func pdf(_ revision: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(revision.uuidString + ".pdf")
    }

    private func metadata(in folder: URL) -> URL { folder.appendingPathComponent("entry.json") }

    private func load(in folder: URL) throws -> Entry? {
        let file = metadata(in: folder)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(Entry.self, from: Data(contentsOf: file))
    }

    private func store(_ entry: Entry, in folder: URL) throws {
        try JSONEncoder().encode(entry).write(to: metadata(in: folder), options: .atomic)
    }

    private func trim(_ folder: URL, keeping entry: Entry) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "pdf" {
            guard let revision = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  !entry.pending || (revision != entry.latest && revision != entry.inFlight) else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func preserve(_ entry: Entry, in folder: URL) {
        guard let recovery else { return }
        let account = folder.deletingLastPathComponent().lastPathComponent
        let name = String(entry.url.deletingPathExtension().lastPathComponent.prefix(80)) + "-WebDAV-" +
            String(account.prefix(8)) + "-" + String(folder.lastPathComponent.prefix(16)) + ".pdf"
        do {
            try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
            let data = try Data(contentsOf: pdf(entry.latest, in: folder), options: .mappedIfSafe)
            try data.write(to: recovery.appendingPathComponent(name), options: .atomic)
        } catch {
            // 即使恢复目录不可写，应用专用队列仍保留完整 PDF。
        }
    }
}
