import SwiftUI

struct WebDAVBrowserView: View {
    let recentPDFs: RecentPDFStore
    @State private var configuration: WebDAVConfiguration?
    @State private var index: WebDAVIndex?
    @State private var editing = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if let configuration {
                    WebDAVFolderView(client: WebDAVClient(configuration: configuration), index: index,
                                     directory: configuration.root, title: "WebDAV", onOpened: recentPDFs.record)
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
            .onAppear {
                if configuration == nil {
                    do { setConnection(try WebDAVKeychain.load()) }
                    catch { failure = error.localizedDescription }
                }
            }
            .alert("无法打开 WebDAV 设置", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("好") { failure = nil } } message: { Text(failure ?? "") }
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

    private struct Query: Hashable {
        let text: String
        let refreshID: UUID?
    }

    private struct Snapshot {
        let query: Query
        var result = WebDAVClient.SearchResults()
        var loading = true
        var fromCache = false
        var failure: String?
        var progress: WebDAVClient.SearchProgress?
    }

    private var query: Query {
        Query(text: text.trimmingCharacters(in: .whitespacesAndNewlines), refreshID: refreshID)
    }

    var body: some View {
        let request = query
        let state = snapshot.flatMap { $0.query == request ? $0 : nil } ?? Snapshot(query: request)
        let result = state.result
        List {
            if state.loading {
                if request.text.isEmpty {
                    ProgressView("正在读取目录…")
                } else if let progress = state.progress {
                    ProgressView(value: Double(progress.checkedFolders), total: Double(progress.discoveredFolders)) {
                        Text("已检查 \(progress.checkedFolders) / 已发现 \(progress.discoveredFolders) 个目录")
                    }
                    .progressViewStyle(.linear)
                } else {
                    ProgressView(state.fromCache ? "正在核对服务器目录…" : "正在搜索目录…")
                }
            }
            if let failure = state.failure, !state.fromCache {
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
                if !state.loading {
                    if let failure = state.failure {
                        LabeledContent {
                            Button("重试") { refreshID = UUID() }
                        } label: {
                            Text("当前显示本机索引，可能未包含最新改动。\n\(failure)")
                        }
                    } else if result.unreadableFolders > 0 {
                        LabeledContent {
                            Button("重试") { refreshID = UUID() }
                        } label: {
                            Text("有 \(result.unreadableFolders) 个目录未能完整读取，搜索结果可能不完整。")
                        }
                    }
                    if result.reachedResultLimit {
                        Text("已显示 \(result.entries.count) 个匹配文件。可输入更具体的关键词。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if result.entries.isEmpty && result.unreadableFolders == 0 && state.failure == nil {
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
        guard !Task.isCancelled, query == request else { return }
        // 返回搜索结果时保留现有列表。输入新关键词或下拉刷新会生成新请求。
        if !request.text.isEmpty, snapshot?.query == request, snapshot?.loading == false { return }
        snapshot = Snapshot(query: request)
        let force = request.refreshID != finishedRefreshID
        var cached: WebDAVClient.SearchResults?
        do {
            let result: WebDAVClient.SearchResults
            if request.text.isEmpty {
                let listing = try await client.fetchDirectory(directory)
                try? await index?.record(listing, at: directory)
                result = .init(entries: listing.entries, unreadableFolders: listing.hasUnavailableChildren ? 1 : 0)
            } else {
                cached = try? await index?.search(request.text, under: directory)
                let fresh = !force && cached != nil
                    ? (try? await index?.isFresh(directory)) == true : false
                guard !Task.isCancelled, query == request else { return }
                if fresh, let cached {
                    snapshot = Snapshot(query: request, result: cached, loading: false)
                    return
                }
                if let cached, !cached.entries.isEmpty {
                    snapshot = Snapshot(query: request, result: cached, fromCache: true)
                }
                // 输入停顿后才开始更新。关键词改变只取消这个结果视图，
                // 同一目录已经开始的更新由索引接管。
                try await Task.sleep(for: .milliseconds(350))
                let searchIndex = cached == nil ? nil : index
                let (updates, progress) = AsyncStream.makeStream(of: WebDAVClient.SearchProgress.self,
                                                               bufferingPolicy: .bufferingNewest(1))
                let displayProgress = Task { @MainActor in
                    for await event in updates {
                        let partial = if let online = event.onlineResults { online }
                            else { try? await searchIndex?.search(request.text, under: directory) }
                        guard !Task.isCancelled, query == request, var state = snapshot, state.loading else { return }
                        state.progress = event
                        if let partial {
                            state.result = partial
                            state.fromCache = event.onlineResults == nil && !partial.entries.isEmpty
                        }
                        snapshot = state
                    }
                }
                defer { displayProgress.cancel() }
                result = try await client.search(request.text, under: directory, index: searchIndex, force: force,
                                                 progress: progress)
            }
            guard !Task.isCancelled, query == request else { return }
            finishedRefreshID = request.refreshID
            snapshot = Snapshot(query: request, result: result, loading: false)
        } catch {
            guard !Task.isCancelled, query == request else { return }
            finishedRefreshID = request.refreshID
            switch error as? WebDAVFailure {
            case .login?, .permission?, .missing?: cached = nil
            default:
                if let state = snapshot, state.fromCache { cached = state.result }
            }
            if let cached, !cached.entries.isEmpty {
                snapshot = Snapshot(query: request, result: cached, loading: false,
                                    fromCache: true, failure: error.localizedDescription)
            } else {
                snapshot = Snapshot(query: request, loading: false, failure: error.localizedDescription)
            }
        }
    }
}
