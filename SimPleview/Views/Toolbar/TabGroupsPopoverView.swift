import SwiftUI
#if os(macOS)
import AppKit
import Combine
import UniformTypeIdentifiers

/// 在 Popover 中展示当前的窗口/标签页分组
struct TabGroupsPopoverView: View {
    @ObservedObject var registry = WindowRegistry.shared
    @State private var contentHeight: CGFloat = 100
    @AppStorage("appLanguage") var appLanguage: AppLanguage = .zh
    
    private func LS(_ key: String) -> String {
        return SimPleview.L.s(key, appLanguage)
    }
    
    // 原生分组成员与标签栏是否可见无关，管理列表与关闭判断使用同一入口。
    var windowGroups: [[NSWindow]] {
        var groups: [[NSWindow]] = []
        var processedWindowIDs = Set<ObjectIdentifier>()
        
        // 过滤出真正包含我们 App 逻辑的窗口
        let appWindows = registry.controllers.compactMap { $0.window }
        
        for window in appWindows {
            let winID = ObjectIdentifier(window)
            if processedWindowIDs.contains(winID) { continue }
            
            let tabs = registry.tabs(in: window)
            groups.append(tabs)
            for tab in tabs { processedWindowIDs.insert(ObjectIdentifier(tab)) }
        }
        
        return groups
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(LS("Tab Groups"))
                .font(.headline)
                .padding(.vertical, 16)
                .padding(.leading, 32)
                .padding(.trailing, 24)
            
            Divider()
            
            if windowGroups.isEmpty && registry.emptyGroups.isEmpty {
                Text(LS("No open documents"))
                    .foregroundColor(.gray)
                    .padding()
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(Array(windowGroups.enumerated()), id: \.offset) { index, group in
                            WindowGroupSection(windows: group, groupIndex: index + 1, allGroups: windowGroups)
                        }
                        
                        ForEach(Array(registry.emptyGroups.enumerated()), id: \.element.id) { index, emptyGroup in
                            EmptyGroupSection(emptyGroup: emptyGroup, groupIndex: windowGroups.count + index + 1) { updatedGroup in
                                if let idx = registry.emptyGroups.firstIndex(where: { $0.id == updatedGroup.id }) {
                                    registry.emptyGroups[idx] = updatedGroup
                                }
                            } onRemove: {
                                registry.emptyGroups.removeAll { $0.id == emptyGroup.id }
                            }
                        }
                    }
                    .padding()
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(key: ViewHeightKey.self, value: geo.size.height)
                        }
                    )
                }
                .onPreferenceChange(ViewHeightKey.self) { height in
                    DispatchQueue.main.async {
                        self.contentHeight = height
                    }
                }
                .frame(width: 320, height: min(contentHeight, 700))
            }
            
            Divider()
            
            Button(action: {
                registry.emptyGroups.append(EmptyGroup(name: LS("Untitled Group")))
            }) {
                HStack {
                    Spacer()
                    Image(systemName: "plus")
                    Text(LS("New Group"))
                    Spacer()
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Color(NSColor.controlBackgroundColor))
            .onHover { hovering in
                if hovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
        }
        .frame(width: 300)
    }
}

struct WindowGroupSection: View {
    let windows: [NSWindow]
    let groupIndex: Int
    let allGroups: [[NSWindow]]
    @State private var customGroupName: String = ""
    @State private var isEditingName: Bool = false
    @AppStorage("appLanguage") var appLanguage: AppLanguage = .zh
    
    private func LS(_ key: String) -> String {
        return SimPleview.L.s(key, appLanguage)
    }
    
    // 我们用 UserDefaults 来保存自定义分组名称，键是窗口的某个特征
    // 但因为每次拖拽导致窗口组合可能变动，我们需要一个稳定的 Key。
    // 为了简单，我们使用第一个窗口的 windowNumber 作为持久化 Key（它在窗口生命周期内存活）。
    private var groupKey: String {
        if let firstWindow = windows.first {
            return "CustomGroupName_\(firstWindow.windowNumber)"
        }
        return ""
    }
    
    private var defaultGroupTitle: String {
        "\(LS("Group")) \(groupIndex)"
    }
    
    var groupTitle: String {
        if !customGroupName.isEmpty { return customGroupName }
        let savedName = UserDefaults.standard.string(forKey: groupKey)
        return savedName?.isEmpty == false ? savedName! : defaultGroupTitle
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "square.grid.2x2")
                    .foregroundColor(.accentColor)
                
                if isEditingName {
                    TextField("输入分组名称...", text: $customGroupName, onCommit: {
                        UserDefaults.standard.set(customGroupName, forKey: groupKey)
                        WindowRegistry.shared.scheduleSessionCheckpoint()
                        isEditingName = false
                    })
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .frame(maxWidth: .infinity)
                } else {
                    Text(groupTitle)
                        .font(.subheadline)
                        .fontWeight(.bold)
                        .lineLimit(1)
                        .onTapGesture(count: 2) { // 双击重命名
                            customGroupName = groupTitle == defaultGroupTitle ? "" : groupTitle
                            isEditingName = true
                        }
                }
                
                
                Spacer()
                
                if !isEditingName {
                    HStack(spacing: 12) {
                        Button(action: {
                            customGroupName = groupTitle == defaultGroupTitle ? "" : groupTitle
                            isEditingName = true
                        }) {
                            Image(systemName: "pencil")
                                .foregroundColor(.gray)
                        }
                        .buttonStyle(.plain)
                        
                        Button(action: {
                            deleteGroupAndMerge()
                        }) {
                            Image(systemName: "trash")
                                .foregroundColor(.red.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            
            VStack(spacing: 2) {
                ForEach(windows, id: \.hashValue) { window in
                    TabItemView(window: window)
                }
            }
            // 允许把 tab 拖回空分组头部（虽然很少会有空分组，因为没窗口就没组）
            .onDrop(of: [.text], isTargeted: nil) { providers in
                if let draggedWindow = DragDropManager.shared.draggingWindow, let targetWindow = windows.first, draggedWindow !== targetWindow {
                    moveTab(from: draggedWindow, toGroupOf: targetWindow)
                    DragDropManager.shared.draggingWindow = nil
                    return true
                }
                return false
            }
        }
        .padding(.vertical, 6)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.gray.opacity(0.2), lineWidth: 1)
        )
    }
    
    private func moveTab(from draggedWindow: NSWindow, toGroupOf targetWindow: NSWindow) {
        DispatchQueue.main.async {
            if WindowRegistry.shared.tabs(in: targetWindow).contains(draggedWindow) { return }
            targetWindow.addTabbedWindow(draggedWindow, ordered: .above)
            WindowRegistry.shared.objectWillChange.send()
            WindowRegistry.shared.scheduleSessionCheckpoint()
        }
    }
    
    private func deleteGroupAndMerge() {
        guard let currentIndex = allGroups.firstIndex(where: { $0.first == windows.first }) else { return }
        
        let targetGroup: [NSWindow]?
        if currentIndex > 0 {
            targetGroup = allGroups[currentIndex - 1]
        } else if currentIndex + 1 < allGroups.count {
            targetGroup = allGroups[currentIndex + 1]
        } else {
            targetGroup = nil
        }
        
        guard let targetWindow = targetGroup?.first else {
            return
        }
        
        DispatchQueue.main.async {
            for w in windows {
                targetWindow.addTabbedWindow(w, ordered: .above)
            }
            WindowRegistry.shared.objectWillChange.send()
            WindowRegistry.shared.scheduleSessionCheckpoint()
        }
    }
}

struct TabItemView: View {
    let window: NSWindow
    @State private var isHovering = false
    @AppStorage("appLanguage") var appLanguage: AppLanguage = .zh
    
    private func LS(_ key: String) -> String {
        return SimPleview.L.s(key, appLanguage)
    }
    
    var body: some View {
        HStack {
            Image(systemName: "doc.text")
                .foregroundColor(.gray)
            Text(window.title.isEmpty ? LS("Untitled Document") : window.title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            
            if isHovering {
                Button(action: {
                    window.performClose(nil)
                }) {
                    Image(systemName: "xmark")
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .background(isHovering ? Color.accentColor.opacity(0.1) : Color.clear)
        .cornerRadius(6)
        .onHover { hovering in
            isHovering = hovering
        }
        .onTapGesture {
            // 激活此标签页对应的窗口
            window.makeKeyAndOrderFront(nil)
        }
        // 拖拽源
        .onDrag {
            // 传递一个标识符来唯一确定被拖拽的 window
            let provider = NSItemProvider(object: window.title as NSString)
            DragDropManager.shared.draggingWindow = window
            return provider
        }
        // 放置目标 (在某个现有的 Tab 上放开)
        .onDrop(of: [.text], isTargeted: nil) { providers in
            if let draggedWindow = DragDropManager.shared.draggingWindow, draggedWindow !== window {
                // 执行跨窗口 Tab 移动
                moveTab(from: draggedWindow, toGroupOf: window)
                DragDropManager.shared.draggingWindow = nil
                return true
            }
            return false
        }
    }
    
    private func moveTab(from draggedWindow: NSWindow, toGroupOf targetWindow: NSWindow) {
        DispatchQueue.main.async {
            if WindowRegistry.shared.tabs(in: targetWindow).contains(draggedWindow) { return }
            targetWindow.addTabbedWindow(draggedWindow, ordered: .above)
            WindowRegistry.shared.objectWillChange.send()
            WindowRegistry.shared.scheduleSessionCheckpoint()
        }
    }
}



struct EmptyGroupSection: View {
    var emptyGroup: EmptyGroup
    var groupIndex: Int
    var onUpdate: (EmptyGroup) -> Void
    var onRemove: () -> Void
    
    @State private var isHovering = false
    @State private var isEditing = false
    @State private var editingName = ""
    @FocusState private var isFocused: Bool
    @AppStorage("appLanguage") var appLanguage: AppLanguage = .zh
    
    private func LS(_ key: String) -> String {
        return SimPleview.L.s(key, appLanguage)
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "square.grid.2x2")
                    .foregroundColor(.accentColor)
                
                if isEditing {
                    TextField("", text: $editingName, onCommit: {
                        finishEditing()
                    })
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onAppear {
                        editingName = emptyGroup.name
                        isFocused = true
                    }
                } else {
                    Text(displayTitle)
                        .font(.subheadline)
                        .fontWeight(.bold)
                        .lineLimit(1)
                        .onTapGesture(count: 2) {
                            startEditing()
                        }
                }
                
                Spacer()
                
                if !isEditing {
                    HStack(spacing: 12) {
                        Button(action: { startEditing() }) {
                            Image(systemName: "pencil")
                                .foregroundColor(.gray)
                        }
                        .buttonStyle(.plain)
                        
                        Button(action: { onRemove() }) {
                            Image(systemName: "trash")
                                .foregroundColor(.red.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .onHover { hovering in
                isHovering = hovering
            }
            
            // "+" Button to open file
            Button(action: {
                openFileInNewWindow()
            }) {
                HStack {
                    Spacer()
                    Image(systemName: "plus")
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(6)
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
            .onDrop(of: [.text], isTargeted: nil) { providers in
                if let draggedWindow = DragDropManager.shared.draggingWindow {
                    draggedWindow.moveTabToNewWindow(nil)
                    if emptyGroup.name != LS("Untitled Group") && emptyGroup.name != "未命名分组" {
                        let key = "CustomGroupName_\(draggedWindow.windowNumber)"
                        UserDefaults.standard.set(emptyGroup.name, forKey: key)
                    }
                    
                    DragDropManager.shared.draggingWindow = nil
                    WindowRegistry.shared.objectWillChange.send()
                    WindowRegistry.shared.scheduleSessionCheckpoint()
                    onRemove()
                    return true
                }
                return false
            }
        }
        .padding(.vertical, 6)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.gray.opacity(0.2), lineWidth: 1)
        )
    }
    
    private var displayTitle: String {
        (emptyGroup.name == LS("Untitled Group") || emptyGroup.name == "未命名分组") ? "\(LS("Group")) \(groupIndex)" : emptyGroup.name
    }
    
    private func startEditing() {
        editingName = emptyGroup.name
        isEditing = true
    }
    
    private func finishEditing() {
        isEditing = false
        if !editingName.trimmingCharacters(in: .whitespaces).isEmpty {
            var updated = emptyGroup
            updated.name = editingName
            onUpdate(updated)
        }
    }
    
    private func openFileInNewWindow() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            AppDelegate.requestOpenDocument(url, independent: true) { window in
                if emptyGroup.name != LS("Untitled Group") && emptyGroup.name != "未命名分组" {
                    let key = "CustomGroupName_\(window.windowNumber)"
                    UserDefaults.standard.set(emptyGroup.name, forKey: key)
                }
                onRemove()
            }
        }
    }
}

// 简单的单例用来暂存拖拽过程中的引用
class DragDropManager {
    static let shared = DragDropManager()
    weak var draggingWindow: NSWindow?
}

struct ViewHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 100
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
#endif
