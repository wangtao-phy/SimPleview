import SwiftUI

struct WebDAVBrowserView: View {
    let recentPDFs: RecentPDFStore
    @State private var configuration: WebDAVConfiguration?
    @State private var index: WebDAVIndex?
    @State private var connectionLoaded = false
    @State private var editing = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if !connectionLoaded {
                    ProgressView("正在读取连接…").navigationTitle("WebDAV")
                } else if let configuration {
                    WebDAVFolderView(client: WebDAVClient(configuration: configuration), index: index,
                                     directory: configuration.root, title: "WebDAV") { document in
                        Task { await recentPDFs.record(document) }
                    }
                        .id(configuration.indexID)
                } else {
                    ContentUnavailableView {
                        Label("连接 WebDAV", systemImage: "externaldrive.connected.to.line.below")
                    } description: {
                        Text("浏览服务器文件夹，搜索 PDF 文件名，并直接打开文件。")
                    } actions: {
                        Button("添加连接") { editing = true }
                    }
                    .navigationTitle("WebDAV")
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("连接设置", systemImage: "gearshape") { editing = true }
                        .disabled(!connectionLoaded)
                }
            }
            .sheet(isPresented: $editing) {
                WebDAVConnectionForm(configuration: configuration) { value in
                    if let value { try WebDAVKeychain.save(value) } else { try WebDAVKeychain.remove() }
                    let oldIndex = index
                    recentPDFs.replaceWebDAVConnection(configuration, with: value)
                    setConnection(value)
                    Task { await oldIndex?.discard() }
                    editing = false
                }
            }
            .task { await loadConnection() }
            .alert("无法打开 WebDAV 设置", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("好") { failure = nil } } message: { Text(failure ?? "") }
        }
    }

    private func loadConnection() async {
        guard !connectionLoaded else { return }
        async let history: Void = recentPDFs.load()
        // 钥匙串查询可能等待系统服务。无连接也是成功加载的状态，换标签时无需重查。
        let lookup = Task.detached(priority: .utility) { try WebDAVKeychain.load() }
        do {
            let saved = try await lookup.value
            await history
            guard !Task.isCancelled, !connectionLoaded else { return }
            setConnection(saved)
            connectionLoaded = true
        } catch {
            await history
            guard !Task.isCancelled, !connectionLoaded else { return }
            failure = error.localizedDescription
            connectionLoaded = true
        }
    }

    private func setConnection(_ value: WebDAVConfiguration?) {
        configuration = value
        index = value?.indexID.map { WebDAVIndex(id: $0) }
        Task { await WebDAVUploadQueue.shared.use(value.map { WebDAVClient(configuration: $0) }) }
    }
}

private struct WebDAVConnectionForm: View {
    let configuration: WebDAVConfiguration?
    let change: (WebDAVConfiguration?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var failure: String?
    @State private var verification: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("服务器地址") {
                        TextField("服务器地址", text: $address, prompt: Text("https://example.com/webdav/"))
                            .accessibilityLabel("服务器地址")
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("用户名") {
                        TextField("用户名", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("密码") {
                        SecureField("密码或应用密码", text: $password)
                            .textContentType(.password)
                    }
                } header: { Text("WebDAV 连接") }
                footer: { Text("请填写服务器提供的 HTTPS 地址。连接信息保存在本机钥匙串。") }
                    .disabled(verification != nil)
                if verification != nil { ProgressView("验证服务器…") }
                if configuration != nil {
                    Section {
                        Button("移除本机连接", role: .destructive) {
                            do { try change(nil) } catch { failure = error.localizedDescription }
                        }
                        .disabled(verification != nil)
                    }
                }
            }
            .navigationTitle("连接设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("验证并连接") { connect() }
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || verification != nil)
                }
            }
            .alert("无法连接", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("好") { failure = nil } } message: { Text(failure ?? "") }
        }
        .onAppear {
            if let configuration {
                address = configuration.root.absoluteString
                username = configuration.username
                password = configuration.password
            }
        }
        .onDisappear { verification?.cancel() }
    }

    private func connect() {
        do {
            let value = try WebDAVConfiguration(address: address, username: username, password: password)
            verification = Task {
                defer { verification = nil }
                do {
                    _ = try await WebDAVClient(configuration: value).list(value.root)
                    try Task.checkCancellation()
                    try change(value)
                } catch {
                    if !Task.isCancelled { failure = error.localizedDescription }
                }
            }
        } catch { failure = error.localizedDescription }
    }
}

private struct WebDAVFolderView: View {
    let client: WebDAVClient
    let index: WebDAVIndex?
    let directory: URL
    let title: String
    let onOpened: (WebDAVDocument) -> Void
    @State private var opened: WebDAVDocument?
    @State private var text = ""
    @State private var refreshID: UUID?
    @State private var finishedRefreshID: UUID?
    @State private var snapshot: Snapshot?
    @State private var directoryLoadedAt: ContinuousClock.Instant?

    private struct Query: Hashable {
        let text: String
        let refreshID: UUID?
    }

    private struct Snapshot {
        let query: Query
        var result = WebDAVClient.SearchResults()
        var loading = true
        var hasLocalIndex = false
        var failure: String?
        var progress: WebDAVClient.SearchProgress?
    }

    private var query: Query {
        Query(text: text.trimmingCharacters(in: .whitespacesAndNewlines), refreshID: refreshID)
    }

    var body: some View {
        let request = query
        // 本机查询完成前保留已经绘制的文件行，避免输入每个字时列表先清空一帧。
        let state = snapshot.flatMap {
            $0.query == request || (!$0.query.text.isEmpty && !request.text.isEmpty && $0.hasLocalIndex) ? $0 : nil
        } ?? Snapshot(query: request)
        let isCurrent = state.query == request
        let failure = isCurrent ? state.failure : nil
        let result = state.result
        List {
            if state.loading {
                if request.text.isEmpty {
                    ProgressView("正在读取目录…")
                } else if let progress = state.progress {
                    ProgressView(value: Double(progress.checkedFolders), total: Double(progress.discoveredFolders)) {
                        Text("更新网盘目录 · \(progress.checkedFolders) / \(progress.discoveredFolders)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .progressViewStyle(.linear)
                } else if isCurrent && snapshot?.query == request {
                    ProgressView(state.hasLocalIndex ? "正在更新网盘目录…" : "正在搜索网盘…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let failure, !state.hasLocalIndex {
                ContentUnavailableView {
                    Label("暂时无法读取", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text(failure)
                } actions: {
                    Button("重试") { refreshID = UUID() }
                }
            } else {
                ForEach(result.entries) { entry in
                    if entry.isDirectory {
                        NavigationLink {
                            WebDAVFolderView(client: client, index: index, directory: entry.url,
                                             title: entry.title, onOpened: onOpened)
                        } label: {
                            Label(entry.title, systemImage: "folder")
                        }
                    } else {
                        Button {
                            guard isCurrent else { return }
                            opened = WebDAVDocument(client: client, url: entry.url, title: entry.title)
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(entry.title).lineLimit(2)
                                    if !request.text.isEmpty {
                                        Text(entry.url.deletingLastPathComponent().path)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            } icon: { Image(systemName: "doc.richtext") }
                        }
                    }
                }
                if let failure {
                    LabeledContent {
                        Button("重试") { refreshID = UUID() }
                    } label: {
                        Text(request.text.isEmpty ? "当前显示上次读取的目录。\n\(failure)"
                                                  : "当前显示本机索引，可能未包含最新改动。\n\(failure)")
                    }
                } else if isCurrent && result.unreadableFolders > 0 {
                    LabeledContent {
                        Button("重试") { refreshID = UUID() }
                    } label: {
                        Text("有 \(result.unreadableFolders) 个目录未能完整读取，搜索结果可能不完整。")
                    }
                }
                if isCurrent && result.reachedResultLimit {
                    Text("已显示 \(result.entries.count) 个匹配文件。可输入更具体的关键词。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if isCurrent && result.entries.isEmpty {
                    if state.hasLocalIndex && (state.loading || failure != nil || result.unreadableFolders > 0) {
                        Text("本机索引暂未找到匹配文件")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if !state.loading && result.unreadableFolders == 0 && failure == nil {
                        ContentUnavailableView(request.text.isEmpty ? "此目录没有 PDF" : "没有找到匹配的文件",
                                               systemImage: "doc")
                    }
                }
            }
        }
        .navigationTitle(title)
        .searchable(text: $text, prompt: "搜索此目录及子目录的 PDF 文件名")
        .refreshable { refreshID = UUID() }
        .task(id: request) { await load(request) }
        .fullScreenCover(item: $opened) { document in
            NotebookReaderView(webDAV: document, onOpened: { onOpened(document) })
        }
    }

    private func load(_ request: Query) async {
        guard isCurrent(request) else { return }
        // 返回搜索结果时仍检查索引时效。没有本机索引时可保留刚取得的在线结果，
        // 直到换关键词或下拉刷新，避免重复向服务器逐目录搜索。
        if !request.text.isEmpty, snapshot?.query == request,
           snapshot?.loading == false, snapshot?.hasLocalIndex == false { return }
        if request.text.isEmpty { await loadDirectory(request) }
        else { await loadMatches(request) }
    }

    private func loadDirectory(_ request: Query) async {
        let force = request.refreshID != finishedRefreshID
        if !force, snapshot?.query == request, snapshot?.failure == nil, snapshot?.loading == false,
           let directoryLoadedAt, directoryLoadedAt.duration(to: .now) < .seconds(30) { return }

        if !force, let cached = try? await index?.directory(directory, token: nil, force: false) {
            guard isCurrent(request) else { return }
            snapshot = Snapshot(query: request, result: .init(entries: cached), loading: false, hasLocalIndex: true)
            directoryLoadedAt = .now
            return
        }
        guard isCurrent(request) else { return }
        // 标签重返和手动刷新都保留上一次成功的目录，网络响应到达后再替换。
        let previous = snapshot.flatMap { state in
            state.query.text.isEmpty && (state.hasLocalIndex || (!state.loading && state.failure == nil))
                ? state.result : nil
        }
        snapshot = Snapshot(query: request, result: previous ?? .init(), hasLocalIndex: previous != nil)
        do {
            let listing = try await client.fetchDirectory(directory)
            guard isCurrent(request) else { return }
            let result = WebDAVClient.SearchResults(entries: listing.entries,
                unreadableFolders: listing.hasUnavailableChildren ? 1 : 0)
            snapshot = Snapshot(query: request, result: result, loading: false)
            directoryLoadedAt = .now
            finishedRefreshID = request.refreshID
            try? await index?.record(listing, at: directory)
        } catch {
            guard isCurrent(request) else { return }
            let available: WebDAVClient.SearchResults?
            switch error as? WebDAVFailure {
            case .login?, .permission?, .missing?: available = nil
            default: available = previous
            }
            snapshot = Snapshot(query: request, result: available ?? .init(), loading: false,
                                hasLocalIndex: available != nil, failure: error.localizedDescription)
            finishedRefreshID = request.refreshID
        }
    }

    private func loadMatches(_ request: Query) async {
        let force = request.refreshID != finishedRefreshID
        let local = try? await index?.search(request.text, under: directory)
        guard isCurrent(request) else { return }
        if !force, let local, local.fresh {
            snapshot = Snapshot(query: request, result: local.result, loading: false, hasLocalIndex: true)
            return
        }
        var revision = local?.revision
        var state = Snapshot(query: request, result: local?.result ?? .init(), hasLocalIndex: local != nil)
        if state.hasLocalIndex, snapshot?.hasLocalIndex == true, snapshot?.loading == true {
            state.progress = snapshot?.progress
        }
        snapshot = state

        do {
            let updates: AsyncThrowingStream<WebDAVClient.SearchUpdate, Error>
            if let index, state.hasLocalIndex {
                updates = try await index.refresh(using: client, under: directory, force: force)
            } else {
                // 只有逐词在线匹配才要等输入停顿。索引核对可以在输入时立即开始。
                try await Task.sleep(for: .milliseconds(200))
                updates = client.searchOnline(request.text, under: directory)
            }
            for try await update in updates {
                if let index, let lastSeen = revision,
                   let matches = try await index.search(request.text, under: directory, after: lastSeen) {
                    state.result = matches.result
                    revision = matches.revision
                }
                guard isCurrent(request) else { return }
                switch update {
                case .progress(let progress):
                    state.progress = progress
                    if let online = progress.onlineResults { state.result = online }
                    snapshot = state
                    // 流只保留最新事件。短暂合并界面更新仍会处理最后一次入库，
                    // 即使其他目录随后卡在网络上。
                    try await Task.sleep(for: .milliseconds(120))
                case .finished(let result):
                    state.loading = false
                    state.progress = nil
                    if state.hasLocalIndex { state.result.unreadableFolders = result.unreadableFolders }
                    else { state.result = result }
                    finishedRefreshID = request.refreshID
                    snapshot = state
                }
            }
        } catch {
            guard isCurrent(request) else { return }
            finishedRefreshID = request.refreshID
            state.loading = false
            state.progress = nil
            state.failure = error.localizedDescription
            switch error as? WebDAVFailure {
            case .login?, .permission?, .missing?:
                state.result = .init()
                state.hasLocalIndex = false
            default: break
            }
            snapshot = state
        }
    }

    private func isCurrent(_ request: Query) -> Bool { !Task.isCancelled && query == request }
}
