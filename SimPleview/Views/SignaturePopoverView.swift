import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct SignaturePopoverView: View {
    @ObservedObject var state: AppState
    @ObservedObject var uiState: UIState
    @ObservedObject private var settings = SignatureFolderSettings.shared
    @State private var signatures: [String] = []
    @State private var isLoading = true
    @State private var isInserting = false
    @State private var accessError: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 2)

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(state.L("Signatures")).font(.headline)
                Spacer()
                Button { selectSignature(folder: false) } label: {
                    Image(systemName: "plus").font(.body.weight(.bold))
                }
                .buttonStyle(.plain)
                .help(state.L("Import new signature"))
                .accessibilityLabel(state.L("Import new signature"))
            }
            .padding(12)
            .background(Color.primary.opacity(0.05))

            Divider()

            if isLoading {
                ProgressView().controlSize(.small).frame(height: 80)
            } else if let accessError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(state.L("Signature Folder Access Needed")).font(.callout)
                    Text(accessError).font(.caption).foregroundStyle(.secondary)
                    Button(state.L("Authorize Signature Folder…")) { selectSignature(folder: true) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            } else if signatures.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "signature").font(.system(size: 30)).foregroundStyle(.secondary)
                    Text(state.L("No signatures found")).font(.subheadline)
                    Text(state.L("Click + to import")).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(signatures, id: \.self) { name in
                            Button { insert(name) } label: {
                                SignatureThumbnail(name: name, folder: settings.folder)
                            }
                            .buttonStyle(.plain)
                            .disabled(isInserting)
                            .accessibilityLabel(state.L("Insert Signature"))
                            .contextMenu {
                                Button(role: .destructive) { deleteSignature(name) } label: {
                                    Label(state.L("Delete"), systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(height: min(300, CGFloat((signatures.count + 1) / 2) * 70 + 14))
            }
            if let issue = uiState.signatureLibraryIssue {
                Text(issue)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .frame(width: 260)
        .task(id: settings.folder) { await loadSignatures() }
    }

    private func loadSignatures() async {
        let folder = settings.folder
        isLoading = true
        accessError = nil
        do {
            let images = try await SignatureLibrary.shared.images(in: folder)
            guard !Task.isCancelled, settings.folder == folder else { return }
            signatures = images
        } catch {
            guard !Task.isCancelled, settings.folder == folder else { return }
            signatures = []
            accessError = error.localizedDescription
        }
        isLoading = false
    }

    private func insert(_ name: String) {
        guard let page = state.pdfView.currentPage else { return }
        let folder = settings.folder
        isInserting = true
        uiState.signatureLibraryIssue = nil
        Task {
            defer { isInserting = false }
            do {
                let data = try await SignatureLibrary.shared.imageData(name, in: folder)
                // 读图时可能换页或切换签名目录。只向点击时的页面放置该签名。
                guard !state.isClosed, state.pdfView.currentPage === page, settings.folder == folder else { return }
                if state.activeType != .none { state.activeType = .none }
                state.processAndInsertSignature(imageData: data)
                uiState.isShowingSignaturePopover = false
            } catch { uiState.signatureLibraryIssue = error.localizedDescription }
        }
    }

    private func selectSignature(folder: Bool) {
        guard !state.isClosed, NSApp.modalWindow == nil else { return }
        if let panel = state.filePanel { panel.makeKeyAndOrderFront(nil); return }
        guard state.hostingWindow?.attachedSheet == nil else { return }
        let destination = settings.folder
        let panel = folder ? settings.makeFolderPicker(prompt: state.L("Select")) : NSOpenPanel()
        if !folder {
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
        }
        uiState.isShowingSignaturePopover = false
        uiState.signatureLibraryIssue = nil
        state.filePanel = panel
        let completion: (NSApplication.ModalResponse) -> Void = { [weak state, weak uiState, settings] response in
            state?.filePanel = nil
            guard let state, !state.isClosed, response == .OK, let url = panel.url else { return }
            Task { [weak state, weak uiState] in
                do {
                    if folder { try await settings.setFolder(url) }
                    else { try await SignatureLibrary.shared.importImage(from: url, into: destination) }
                } catch SignatureLibrary.ImportError.unsupportedImage {
                    uiState?.signatureLibraryIssue = state?.L("No usable signature images")
                } catch { uiState?.signatureLibraryIssue = error.localizedDescription }
                // 只重新打开当前文档的浮窗，后台标签页保持安静。
                if let state, !state.isClosed, state.hostingWindow?.isKeyWindow == true {
                    uiState?.isShowingSignaturePopover = true
                }
            }
        }
        if let window = state.hostingWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private func deleteSignature(_ name: String) {
        let folder = settings.folder
        Task {
            do {
                try await SignatureLibrary.shared.remove(name, from: folder)
                guard settings.folder == folder else { return }
                withAnimation { signatures.removeAll { $0 == name } }
                uiState.signatureLibraryIssue = nil
            } catch { uiState.signatureLibraryIssue = error.localizedDescription }
        }
    }
}

private struct SignatureThumbnail: View {
    let name: String
    let folder: SignatureFolder
    @State private var thumbnail: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04))
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFit().padding(8)
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .frame(height: 60)
        .contentShape(Rectangle())
        .task(id: folder) {
            let image = try? await SignatureLibrary.shared.thumbnail(name, in: folder)
            if !Task.isCancelled { thumbnail = image }
        }
    }
}
