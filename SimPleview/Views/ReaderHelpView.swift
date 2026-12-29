import AppKit
import SwiftUI

@MainActor
final class ReaderHelpWindow: NSObject, NSWindowDelegate {
    static let shared = ReaderHelpWindow()
    private var controller: NSWindowController?

    func open(language: AppLanguage) {
        let title = L.s("SimPleview Help", language)
        if let window = controller?.window {
            window.title = title
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 590),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.title = title
        window.contentViewController = NSHostingController(rootView: ReaderHelpView())
        window.setContentSize(NSSize(width: 800, height: 590))
        window.contentMinSize = NSSize(width: 540, height: 360)
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        let controller = NSWindowController(window: window)
        self.controller = controller
        controller.showWindow(nil)
    }

    func windowWillClose(_ notification: Notification) { controller = nil }
}

struct ReaderHelpTopic: Identifiable {
    let title: String
    let paragraphs: [String]
    var id: String { title }

    /// 文档只有主题标题和纯文本段落。打开帮助时才读取应用内的对应语言文件。
    static func load(language: AppLanguage) -> [Self] {
        guard let url = Bundle.main.url(forResource: "ReaderGuide-\(language.rawValue)", withExtension: "md"),
              let document = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return document.components(separatedBy: "\n## ").dropFirst().compactMap { section in
            let parts = section.split(separator: "\n", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let title = parts[0].trimmingCharacters(in: .whitespaces)
            let paragraphs = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n\n").filter { !$0.isEmpty }
            return title.isEmpty || paragraphs.isEmpty ? nil : Self(title: title, paragraphs: paragraphs)
        }
    }
}

private struct ReaderHelpView: View {
    @AppStorage("appLanguage") private var language: AppLanguage = .zh
    @State private var topics: [ReaderHelpTopic] = []
    @State private var selection: String?
    @State private var query = ""

    private var results: [ReaderHelpTopic] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return topics }
        return topics.filter {
            $0.title.localizedStandardContains(term) || $0.paragraphs.contains { $0.localizedStandardContains(term) }
        }
    }

    var body: some View {
        let results = results
        HSplitView {
            VStack(spacing: 0) {
                TextField(L.s("Search Help", language), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .padding(10)
                List(results, selection: $selection) { topic in
                    Text(topic.title).tag(topic.id)
                }
                .listStyle(.sidebar)
                .accessibilityLabel(L.s("Help Topics", language))
            }
            .frame(minWidth: 175, idealWidth: 205, maxWidth: 240)

            if let topic = results.first(where: { $0.id == selection }) ?? results.first {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(topic.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        ForEach(topic.paragraphs.indices, id: \.self) { index in
                            let paragraph = topic.paragraphs[index]
                            Text((try? AttributedString(markdown: paragraph,
                                                       options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                                 ?? AttributedString(paragraph))
                                .lineSpacing(4)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(26)
                    .frame(maxWidth: 690, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(topic.id)
                .frame(minWidth: 325, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(L.s(topics.isEmpty ? "Help Could Not Be Opened" : "No Matching Help Topics", language),
                                       systemImage: topics.isEmpty ? "book.closed" : "magnifyingglass")
                    .frame(minWidth: 325, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: language, initial: true) { _, language in topics = ReaderHelpTopic.load(language: language) }
        .onChange(of: results.map(\.id)) { _, ids in
            if selection.map(ids.contains) != true { selection = ids.first }
        }
    }
}
