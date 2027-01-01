import Foundation
import CryptoKit
#if canImport(FoundationXML)
import FoundationXML
#endif

struct WebDAVConfiguration: Codable, Sendable {
    let root: URL
    let username: String
    let password: String
    var indexID: UUID?

    init(address: String, username: String, password: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address), WebDAVPath.components(of: url) != nil else {
            throw PadError.message("请输入完整的 HTTPS WebDAV 目录地址。")
        }
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!username.isEmpty || password.isEmpty), !username.contains(":") else {
            throw PadError.message("请输入有效的 WebDAV 用户名。")
        }
        self.root = WebDAVPath.directory(url)
        self.username = username
        self.password = password
        self.indexID = UUID()
    }
}

struct WebDAVEntry: Identifiable, Sendable {
    let url: URL
    let title: String
    let isDirectory: Bool
    var syncToken: String? = nil
    var id: URL { url }
}

struct WebDAVDocument: Identifiable, Sendable {
    let client: WebDAVClient
    let url: URL
    let title: String
    var id: URL { url }
}

struct WebDAVVersion: Codable, Equatable, Sendable {
    let contentHash: Data
    let entityTag: String?
    let tagFromDownload: Bool
}

struct WebDAVClient: Sendable {
    let configuration: WebDAVConfiguration
    let session: URLSession

    private static let maxConcurrentRequests = 4
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        config.httpMaximumConnectionsPerHost = maxConcurrentRequests
        return URLSession(configuration: config, delegate: WebDAVRedirects(), delegateQueue: nil)
    }()

    init(configuration: WebDAVConfiguration, session: URLSession? = nil) {
        self.configuration = configuration
        self.session = session ?? Self.sharedSession
    }

    struct SearchResults: Sendable {
        var entries: [WebDAVEntry] = []
        var scannedFolders = 0
        var unreadableFolders = 0
        var reachedResultLimit = false
    }

    struct SearchProgress: Sendable {
        let checkedFolders: Int
        let discoveredFolders: Int
        // 在线回退搜索直接带回结果；索引搜索从 SQLite 读取当前关键词的结果。
        let onlineResults: SearchResults?
    }

    enum SearchUpdate: Sendable {
        case progress(SearchProgress)
        case finished(SearchResults)
    }

    struct DirectoryListing: Sendable {
        let entries: [WebDAVEntry]
        let hasUnavailableChildren: Bool
        let syncToken: String?
    }

    struct DirectoryDelta: Sendable {
        struct Change: Sendable {
            let key: String
            let entry: WebDAVEntry?
        }

        let token: String
        let changes: [Change]
    }

    func list(_ directory: URL) async throws -> [WebDAVEntry] {
        try await fetchDirectory(directory).entries
    }

    func fetchDirectory(_ directory: URL) async throws -> DirectoryListing {
        let directory = WebDAVPath.directory(directory)
        guard let parent = WebDAVPath.components(of: directory) else { throw WebDAVFailure.location }
        var request = try makeRequest("PROPFIND", for: directory)
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:displayname/><D:getcontenttype/><D:sync-token/></D:prop></D:propfind>
        """.utf8)
        let (data, _) = try await download(request, limit: 16 * 1024 * 1024, status: 207)
        let response = try WebDAVListing.parseResponse(data)
        var entries: [URL: WebDAVEntry] = [:]
        var hasUnavailableChildren = response.hasIncompleteItems
        var syncToken: String?
        for item in response.items {
            guard let url = URL(string: item.href, relativeTo: directory)?.absoluteURL,
                  let path = WebDAVPath.components(of: url), WebDAVPath.sameHost(url, directory),
                  path.starts(with: parent), path.count <= parent.count + 1 else { continue }
            // HTTP 207 可在 XML 内单独报告当前目录或成员的访问错误。
            if let status = item.status, !(200..<300).contains(status) {
                if path == parent { throw WebDAVFailure(status: status) }
                hasUnavailableChildren = true
                continue
            }
            if path == parent {
                syncToken = item.syncToken
                continue
            }
            if let entry = Self.entry(for: item, at: url) { entries[entry.url] = entry }
        }
        return DirectoryListing(entries: Self.sorted(entries.values), hasUnavailableChildren: hasUnavailableChildren, syncToken: syncToken)
    }

    private static func entry(for item: WebDAVListing.Item, at url: URL) -> WebDAVEntry? {
        let title = item.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        // 有些服务器省略 resourcetype，但集合地址仍带尾部斜线。
        let isDirectory = item.isDirectory ?? url.hasDirectoryPath
        let mediaType = item.contentType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isDirectory || url.pathExtension.lowercased() == "pdf"
            || title?.lowercased().hasSuffix(".pdf") == true || mediaType == "application/pdf" else { return nil }
        return WebDAVEntry(url: isDirectory ? WebDAVPath.directory(url) : url,
                           title: title.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent,
                           isDirectory: isDirectory, syncToken: isDirectory ? item.syncToken : nil)
    }

    private static func sorted(_ entries: some Sequence<WebDAVEntry>) -> [WebDAVEntry] {
        entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    /// RFC 6578 的一级 REPORT 只传直接子项的差量。不完整的报告由调用方
    /// 回到当前目录的 PROPFIND，保证索引不会因缺少某个响应而丢文件。
    private func fetchDelta(_ directory: URL, after previousToken: String) async throws -> DirectoryDelta {
        guard let parent = WebDAVPath.components(of: directory) else { throw WebDAVFailure.location }
        let token = previousToken.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        var request = try makeRequest("REPORT", for: directory)
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
        <D:sync-collection xmlns:D="DAV:"><D:sync-token>\(token)</D:sync-token><D:sync-level>1</D:sync-level>
        <D:prop><D:resourcetype/><D:displayname/><D:getcontenttype/><D:sync-token/></D:prop></D:sync-collection>
        """.utf8)
        let (data, _) = try await download(request, limit: 16 * 1024 * 1024, status: 207)
        let report = try WebDAVListing.parseResponse(data)
        guard let nextToken = report.syncToken, !report.hasIncompleteItems else { throw WebDAVFailure.response }
        var changes: [DirectoryDelta.Change] = []
        for item in report.items {
            guard let url = URL(string: item.href, relativeTo: directory)?.absoluteURL,
                  let path = WebDAVPath.components(of: url), WebDAVPath.sameHost(url, directory),
                  path.starts(with: parent), path.count == parent.count + 1 else { throw WebDAVFailure.response }
            let key = try WebDAVPath.directoryKey(url)
            let entry: WebDAVEntry?
            if item.status == 404 {
                entry = nil
            } else {
                guard item.hasProperties, item.status.map({ (200..<300).contains($0) }) ?? true else {
                    throw WebDAVFailure.response
                }
                entry = Self.entry(for: item, at: url)
            }
            changes.append(.init(key: key, entry: entry))
        }
        return DirectoryDelta(token: nextToken, changes: changes)
    }

    private func updateDirectory(_ directory: URL, index: WebDAVIndex?) async throws -> (DirectoryListing, Bool) {
        if let index, let token = try? await index.deltaToken(at: directory) {
            do {
                let delta = try await fetchDelta(directory, after: token)
                if let folders = try await index.recordDelta(delta, at: directory, after: token) {
                    return (.init(entries: folders, hasUnavailableChildren: false, syncToken: delta.token), true)
                }
                // 并行浏览或更新已经取得较新的目录时，直接采用这份快照。
                if let folders = try await index.directory(directory, token: nil, force: false, foldersOnly: true) {
                    return (.init(entries: folders, hasUnavailableChildren: false, syncToken: nil), true)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch WebDAVFailure.login {
                throw WebDAVFailure.login
            } catch WebDAVFailure.connection {
                throw WebDAVFailure.connection
            } catch WebDAVFailure.status(let status) where status == 405 || status == 501 {
                try await index.deferDelta(at: directory)
            } catch {
                // 令牌过期或差量不完整时，只重新列出该目录。
            }
        }
        let listing = try await fetchDirectory(directory)
        let indexed = if let index { (try? await index.record(listing, at: directory)) != nil } else { false }
        // 建索引时文件已经写入 SQLite，扫描下一层只需要知道有哪些子目录。
        let entries = index == nil ? listing.entries : listing.entries.filter(\.isDirectory)
        return (.init(entries: entries, hasUnavailableChildren: listing.hasUnavailableChildren, syncToken: listing.syncToken), indexed)
    }

    /// 索引无法读取时才逐目录在线匹配。离开当前查询会取消这条专用扫描。
    func searchOnline(_ text: String, under directory: URL) -> AsyncThrowingStream<SearchUpdate, Error> {
        let (updates, output) = AsyncThrowingStream<SearchUpdate, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                let terms = text.split(whereSeparator: \.isWhitespace).map(String.init)
                let result = try await scan(under: WebDAVPath.directory(directory), terms: terms, index: nil, force: false) {
                    output.yield(.progress($0))
                }
                output.yield(.finished(result))
                output.finish()
            } catch { output.finish(throwing: error) }
        }
        output.onTermination = { _ in task.cancel() }
        return updates
    }

    func refreshIndex(under directory: URL, index: WebDAVIndex, force: Bool,
                      onProgress: @Sendable (SearchProgress) async -> Void) async throws -> SearchResults {
        try await index.markStale(directory)
        return try await scan(under: directory, terms: [], index: index, force: force, onProgress: onProgress)
    }

    private func scan(under directory: URL, terms: [String], index: WebDAVIndex?, force: Bool,
                      onProgress: @Sendable (SearchProgress) async -> Void) async throws -> SearchResults {
        typealias PendingFolder = (url: URL, token: String?)
        typealias Scan = (url: URL, listing: Result<DirectoryListing, Error>, indexed: Bool)
        return try await withThrowingTaskGroup(of: Scan.self) { group in
            var queue: [PendingFolder] = [(directory, nil)]
            var visited: Set<URL> = [directory]
            var cursor = 0, inFlight = 0
            var result = SearchResults()
            var indexedAll = index != nil
            while true {
                try Task.checkCancellation()
                while inFlight < Self.maxConcurrentRequests, cursor < queue.count {
                    let folder = queue[cursor]
                    cursor += 1
                    inFlight += 1
                    group.addTask {
                        if let index, let cached = try? await index.directory(folder.url, token: folder.token,
                                                                              force: force, foldersOnly: true) {
                            let listing = DirectoryListing(entries: cached, hasUnavailableChildren: false, syncToken: nil)
                            return (folder.url, .success(listing), true)
                        }
                        do {
                            let (listing, indexed) = try await updateDirectory(folder.url, index: index)
                            return (folder.url, .success(listing), indexed)
                        } catch { return (folder.url, .failure(error), false) }
                    }
                }
                guard let scan = try await group.next() else { break }
                try Task.checkCancellation()
                inFlight -= 1
                result.scannedFolders += 1
                indexedAll = indexedAll && scan.indexed
                switch scan.listing {
                case .success(let folder):
                    if folder.hasUnavailableChildren { result.unreadableFolders += 1 }
                    for entry in folder.entries {
                        if entry.isDirectory {
                            if visited.insert(entry.url).inserted { queue.append((entry.url, entry.syncToken)) }
                        } else if !terms.isEmpty, !result.reachedResultLimit,
                                  terms.allSatisfy(entry.title.localizedStandardContains)
                                    || terms.allSatisfy(entry.url.lastPathComponent.localizedStandardContains) {
                            if result.entries.count == 200 {
                                result.reachedResultLimit = true
                                group.cancelAll()
                                return result
                            }
                            result.entries.append(entry)
                        }
                    }
                case .failure(let error):
                    // 起始目录读不到就报告原因。某个子目录失败时保留其他目录的结果。
                    if let status = error as? WebDAVFailure {
                        switch status {
                        case .missing, .permission: try? await index?.remove(scan.url)
                        default: break
                        }
                    }
                    if result.scannedFolders == 1 { throw error }
                    result.unreadableFolders += 1
                }
                // 每次目录完成都保留一个最新快照，界面负责限频。若后续目录很慢，
                // 本次入库的匹配仍能显示，不需要等到下一次网络响应。
                await onProgress(SearchProgress(checkedFolders: result.scannedFolders,
                                                discoveredFolders: visited.count,
                                                onlineResults: index == nil ? result : nil))
            }
            if let index {
                if indexedAll, result.unreadableFolders == 0 { try await index.markFresh(directory) }
                else if result.unreadableFolders == 0 { throw CocoaError(.fileWriteUnknown) }
            }
            return result
        }
    }

    func read(_ url: URL) async throws -> (data: Data, version: WebDAVVersion) {
        let (data, downloadTag) = try await readContents(url)
        // CDN 响应的 ETag 不代表原件。重定向时查询原始 WebDAV URL 的版本属性。
        let tag = if let downloadTag { downloadTag } else { try? await resourceTag(at: url) }
        try Task.checkCancellation()
        return (data, WebDAVVersion(contentHash: Self.contentHash(data), entityTag: tag, tagFromDownload: downloadTag != nil))
    }

    /// 只为旧打开记录补封面。大文档在用户主动打开时利用已有正文生成封面。
    func readForCover(_ url: URL) async throws -> Data {
        let limit = 12 * 1024 * 1024
        var request = try makeRequest("GET", for: url)
        request.timeoutInterval = 15
        let (bytes, response) = try await session.bytes(for: request)
        // 服务端忽略长度或采用分块传输时，也在达到本机上限后终止网络任务。
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw WebDAVFailure.response }
        let length = response.expectedContentLength
        guard length <= limit else { throw WebDAVFailure.size }
        var data = Data()
        if length > 0 { data.reserveCapacity(Int(length)) }
        for try await byte in bytes {
            guard data.count < limit else { throw WebDAVFailure.size }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    private func readContents(_ url: URL) async throws -> (data: Data, tag: String?) {
        let request = try makeRequest("GET", for: url)
        let (data, response) = try await download(request, limit: 512 * 1024 * 1024, status: 200)
        // 重定向到下载站的 ETag 可能只代表 CDN 内容，不能用来覆盖 WebDAV 原文件。
        let canonical = response.url.map { WebDAVPath.sameResource(url, $0) } ?? false
        return (data, canonical ? Self.strongTag(response.value(forHTTPHeaderField: "ETag")) : nil)
    }

    func put(_ file: URL, at url: URL, expected: WebDAVVersion) async throws -> WebDAVVersion {
        let localHash = Self.contentHash(try Data(contentsOf: file, options: .mappedIfSafe))
        let current = try await read(url).version
        if current.contentHash == localHash { return current }
        guard current.contentHash == expected.contentHash else { throw WebDAVFailure.conflict }
        if let tag = expected.entityTag {
            guard let currentTag = current.entityTag else { throw WebDAVFailure.unconfirmed }
            guard tag == currentTag else { throw WebDAVFailure.conflict }
        }

        // 下载重定向时使用原始地址的版本属性。服务器支持锁时，把最后一次版本
        // 核对和实际写入放在同一短期锁内，防止两个客户端同时覆盖。
        let status: Int
        if !current.tagFromDownload, let tag = current.entityTag, let lock = try await acquireLock(at: url) {
            let result: Result<Int, Error>
            do {
                guard let lockedTag = try await resourceTag(at: url) else { throw WebDAVFailure.unconfirmed }
                guard lockedTag == tag else { throw WebDAVFailure.conflict }
                result = .success(try await upload(file, at: url, current: current, lock: lock))
            } catch { result = .failure(error) }
            // 写入结束即解锁。取消时也尝试释放，读回校验无需继续占有写锁。
            await Task { await releaseLock(lock, at: url) }.value
            status = try result.get()
        } else {
            status = try await upload(file, at: url, current: current, lock: nil)
        }

        // 123 等网盘覆盖现有文件也可能返回 201。只以读回的正文确认版本。
        let confirmed = try await read(url).version
        if confirmed.contentHash == localHash { return confirmed }
        if status != 412, confirmed.contentHash == current.contentHash { throw WebDAVFailure.unconfirmed }
        throw WebDAVFailure.conflict
    }

    private func upload(_ file: URL, at url: URL, current: WebDAVVersion, lock: String?) async throws -> Int {
        var request = try makeRequest("PUT", for: url)
        request.setValue("application/pdf", forHTTPHeaderField: "Content-Type")
        request.setValue(current.entityTag ?? "*", forHTTPHeaderField: "If-Match")
        if let lock { request.setValue("(\(lock))", forHTTPHeaderField: "If") }
        try Task.checkCancellation()
        let response: URLResponse
        do { (_, response) = try await session.upload(for: request, fromFile: file) }
        catch { throw Self.networkError(error) }
        guard let http = response as? HTTPURLResponse else { throw WebDAVFailure.response }
        let status = http.statusCode
        guard (200..<300).contains(status) || status == 412 else { throw WebDAVFailure(status: status) }
        return status
    }

    private func acquireLock(at url: URL) async throws -> String? {
        var request = try makeRequest("LOCK", for: url)
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("Second-300", forHTTPHeaderField: "Timeout")
        request.setValue("*", forHTTPHeaderField: "If-Match")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
        <D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>
        """.utf8)
        let response = try await lockRequest(request)
        switch response.statusCode {
        case 400, 403, 405, 501: return nil
        case 200, 201:
            // 锁令牌是服务端的透明值。123 等服务器在尖括号内返回裸标识，
            // 只校验它能安全地原样放回请求头，不按 URL 解释。
            guard let token = response.value(forHTTPHeaderField: "Lock-Token")?.trimmingCharacters(in: .whitespaces),
                  token.first == "<", token.last == ">", (3...2048).contains(token.utf8.count),
                  token.dropFirst().dropLast().utf8.allSatisfy({ (0x21...0x7e).contains($0) && $0 != 60 && $0 != 62 }) else {
                throw WebDAVFailure.unconfirmed
            }
            if response.statusCode == 201 {
                await releaseLock(token, at: url)
                throw WebDAVFailure.missing
            }
            return token
        default: throw WebDAVFailure(status: response.statusCode)
        }
    }

    private func releaseLock(_ token: String, at url: URL) async {
        guard var request = try? makeRequest("UNLOCK", for: url) else { return }
        request.setValue(token, forHTTPHeaderField: "Lock-Token")
        _ = try? await lockRequest(request)
    }

    private func lockRequest(_ request: URLRequest) async throws -> HTTPURLResponse {
        let response: URLResponse
        do { (_, response) = try await session.data(for: request) }
        catch { throw Self.networkError(error) }
        guard let http = response as? HTTPURLResponse else { throw WebDAVFailure.response }
        return http
    }

    private func resourceTag(at url: URL) async throws -> String? {
        var request = try makeRequest("PROPFIND", for: url)
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("<D:propfind xmlns:D=\"DAV:\"><D:prop><D:getetag/></D:prop></D:propfind>".utf8)
        let (data, _) = try await download(request, limit: 256 * 1024, status: 207)
        for item in try WebDAVListing.parse(data) {
            guard let href = URL(string: item.href, relativeTo: url)?.absoluteURL,
                  WebDAVPath.sameResource(url, href), item.status.map({ (200..<300).contains($0) }) ?? true else { continue }
            if let tag = Self.strongTag(item.entityTag) { return tag }
        }
        return nil
    }

    private func makeRequest(_ method: String, for url: URL) throws -> URLRequest {
        guard WebDAVPath.sameHost(url, configuration.root),
              let path = WebDAVPath.components(of: url),
              let root = WebDAVPath.components(of: configuration.root),
              path.starts(with: root) else { throw WebDAVFailure.location }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if !configuration.username.isEmpty {
            let pair = Data("\(configuration.username):\(configuration.password)".utf8)
            request.setValue("Basic \(pair.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func download(_ request: URLRequest, limit: Int, status: Int) async throws -> (Data, HTTPURLResponse) {
        let (file, response): (URL, URLResponse)
        do { (file, response) = try await session.download(for: request) }
        catch { throw Self.networkError(error) }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse else { throw WebDAVFailure.response }
        // REPORT 的 405 与普通请求无权限不同，目录浏览仍可走 PROPFIND。
        if request.httpMethod == "REPORT", http.statusCode == 405 { throw WebDAVFailure.status(405) }
        guard http.statusCode == status else { throw WebDAVFailure(status: http.statusCode) }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size > 0 else { throw WebDAVFailure.response }
        guard size <= limit else { throw WebDAVFailure.size }
        return (try Data(contentsOf: file, options: .mappedIfSafe), http)
    }

    private static func contentHash(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    private static func strongTag(_ value: String?) -> String? {
        guard let tag = value?.trimmingCharacters(in: .whitespaces), tag.count >= 2,
              tag.first == "\"",
              tag.last == "\"",
              tag.dropFirst().dropLast().utf8.allSatisfy({ $0 == 0x21 || (0x23...0x7E).contains($0) || $0 >= 0x80 })
        else { return nil }
        return tag
    }

    private static func networkError(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        return WebDAVFailure.connection
    }
}

enum WebDAVPath {
    static func directoryKey(_ url: URL) throws -> String {
        guard let parts = components(of: url) else { throw WebDAVFailure.location }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = try parts.map { part in
            guard let key = part.addingPercentEncoding(withAllowedCharacters: unreserved) else { throw WebDAVFailure.location }
            return key
        }
        return encoded.isEmpty ? "/" : "/" + encoded.joined(separator: "/") + "/"
    }
    static func components(of url: URL) -> [String]? {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let encoded = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath else { return nil }
        var parts: [String] = []
        for part in encoded.split(separator: "/") {
            guard let segment = part.removingPercentEncoding,
                  segment != ".", segment != "..", !segment.contains("/"), !segment.contains("\\"),
                  !segment.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
            parts.append(segment)
        }
        return parts
    }

    static func sameHost(_ first: URL, _ second: URL) -> Bool {
        first.scheme?.lowercased() == second.scheme?.lowercased()
            && first.host?.lowercased() == second.host?.lowercased()
            && (first.port ?? 443) == (second.port ?? 443)
    }

    static func sameResource(_ first: URL, _ second: URL) -> Bool {
        guard sameHost(first, second), let path = components(of: first) else { return false }
        return path == components(of: second)
    }

    static func directory(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              !parts.percentEncodedPath.hasSuffix("/") else { return url }
        parts.percentEncodedPath += "/"
        return parts.url ?? url
    }
}

private final class WebDAVRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard task.originalRequest?.httpMethod == "GET", request.httpMethod == "GET",
              let url = request.url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil
        else { completionHandler(nil); return }
        var copy = request
        copy.setValue(nil, forHTTPHeaderField: "Authorization")
        copy.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        completionHandler(copy)
    }
}

enum WebDAVFailure: LocalizedError {
    case connection, unconfirmed, location, response, size, login, permission, missing, conflict, locked, status(Int)

    init(status: Int) {
        switch status {
        case 401: self = .login
        case 403, 405: self = .permission
        case 404, 410: self = .missing
        case 409, 412: self = .conflict
        case 423: self = .locked
        default: self = .status(status)
        }
    }

    var errorDescription: String? {
        switch self {
        case .connection: "无法连接 WebDAV，请检查网络、地址或 HTTPS 证书。"
        case .unconfirmed: "WebDAV 暂未确认更新，稍后会再核对。"
        case .location: "WebDAV 路径超出了已连接的目录。"
        case .response: "WebDAV 返回了空文件或无法读取的目录响应。"
        case .size: "WebDAV 文件或目录响应超过了可打开的大小。"
        case .login: "WebDAV 登录失败，请检查用户名与应用密码。"
        case .permission: "此 WebDAV 帐号没有执行该操作的权限。"
        case .missing: "WebDAV 上的文件或目录已移走。"
        case .conflict: "服务器上的 PDF 已修改，已保留本机改动。"
        case .locked: "这个 PDF 正被其他客户端锁定，请稍后保存。"
        case .status(let status): "WebDAV 请求未完成（HTTP \(status)）。"
        }
    }
}
