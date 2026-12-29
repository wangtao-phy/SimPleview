import SwiftUI
import PDFKit

import AppKit

/// [教程注释：主舞台与根视图]
/// 这是每个单独文档窗口的“大管家”，负责搭建左、中、右三个区域的整体骨架 (NavigationSplitView + Inspector)，
/// 并挂载所有的快捷键、菜单事件和跨平台的界面状态协调。
struct ContentView: View {
    
    // [核心概念：@StateObject]
    // 这是 SwiftUI 中极度重要的数据声明方式。
    // 它告诉系统：“我是这个对象 (AppState) 的主人！请保证在这个 View 存在期间，它不会被销毁”。
    // 这与 @ObservedObject（只是引用别人的对象，生命周期不由自己管）有着本质区别。
    @StateObject var state: AppState
    
    // 同理，生成这个专属窗口自己的界面状态控制器。
    @StateObject var uiState = UIState()
    
    @ObservedObject private var features = FeaturePreferences.shared
    
    // [教程注释：获取系统环境]
    // 监听当前是白天(Light)还是黑夜(Dark)模式，用于后续底层渲染适配。
    @Environment(\.colorScheme) var colorScheme
    
    // [核心概念：@FocusState]
    // SwiftUI 的革命性焦点管理功能，绑定这个布尔值，当它变成 true 时，对应的 TextField 会瞬间获取光标并（在 iOS 上）弹起键盘。
    @FocusState private var isThumbnailFocused: Bool
    
    // 存放快速翻页输入框里的字符串
    @State private var inputPageText: String = ""
    
    // 逆向反向绑定：为了能够在 SwiftUI 里动态改变其宿主原生窗口（NSWindow）的标题栏属性，
    // 我们用一个 @State 把外界真正的指针“钩”进来保存着。
    @State private var hostingWindow: NSWindow?
    
    // 监听休眠时间的改变，以便实时对处于后台的标签页生效
    @AppStorage("hibernationTimeoutStr") var hibernationTimeoutStr: String = "20"
    
    /// 初始化函数（根据是否传了 URL 来创建不同的状态引擎）
    init(url: URL? = nil) {
        // [底层逻辑：手动初始化 @StateObject]
        // 正常我们在定义时写 `= AppState()` 就可以了，但是因为我们需要动态传参 (url)，
        // 所以必须使用 _state（也就是包裹着 AppState 的底层 StateObject 结构体）来进行显式赋值。
        _state = StateObject(wrappedValue: AppState(url: url))
    }
    
    init(state: AppState) {
        _state = StateObject(wrappedValue: state)
    }
    
    // MARK: - Core Application View Structure
    
    var body: some View {
        // [UI 布局：三栏架构之神]
        // NavigationSplitView 是苹果在较新的系统中提供的大杀器，专门为取代旧的 NavigationView 设计。
        // 它自带极其完美的左中右抽屉交互，尤其在 iPad 上会自动适配侧滑手势。
        NavigationSplitView(columnVisibility: $uiState.columnVisibility) {
            // [左侧栏]
            LeftSidebarView(state: state, uiState: uiState, isThumbnailFocused: $isThumbnailFocused)
                // 限制左栏宽度拉伸范围
                .navigationSplitViewColumnWidth(min: 150, ideal: 200, max: 280)
        } detail: {
            HStack(spacing: 0) {
                // [中间主内容区]
                PDFContainerView
                    .navigationTitle(state.fileName)
                    .modifier(MacToolbarModifier(
                        state: state,
                        uiState: uiState,
                        pageNumberInput: AnyView(pageNumberInput)
                    ))
                
                // [右侧边栏]
                // 变通方案：直接放在 HStack 里，这样它的高度自然会受到安全区域（Toolbar 底部）的限制，
                // 分割线绝不会穿透到 Toolbar 上，完美解决重叠问题！
                if uiState.showRightSidebar && !uiState.isSlideshowActive {
                    Divider()
                    RightSidebarView(state: state, uiState: uiState)
                        .frame(width: 250)
                }
            }        }
        .environment(state.liveState)
        // 监听外部应用（如文件管家）调用的 "在 App 中打开此文件" 事件。
        .onChange(of: uiState.isSlideshowActive) { _, isActive in
            if isActive {
                state.enterPresentationMode(uiState: uiState)
            } else {
                state.exitPresentationMode(uiState: uiState)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { notification in
            if let window = notification.object as? NSWindow, window === hostingWindow, uiState.isSlideshowActive {
                window.makeFirstResponder(state.pdfView)
                state.refreshSlideshowPointer()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
            if let window = notification.object as? NSWindow, window === hostingWindow, uiState.isSlideshowActive {
                uiState.isSlideshowActive = false
            }
        }
        .popover(isPresented: $uiState.isShowingAnnotationEditor) {
            AnnotationEditorView(state: state, uiState: uiState)
        }

        // [高级黑科技：窗口状态桥接]
        // WindowAccessor 是一段我们自己封装的原生视图，它可以神不知鬼不觉地爬到树的顶端，
        // 把底层的 NSWindow 拿出来赋给我们的 hostingWindow 变量。
        .background(WindowAccessor(window: $hostingWindow, state: state, uiState: uiState))
        // 响应底层脏数据状态，让 Mac 窗口标题栏自动出现代表“未保存更改”的黑色圆点
        .onReceive(state.documentManager.$isDirty) { isDirty in
            hostingWindow?.isDocumentEdited = isDirty
        }

        // [逻辑流程：休眠机制的实现]
        // 当窗口获得焦点：立即叫醒应用，取消休眠，让内存重组。
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, window === hostingWindow {
                state.updateReadingTracking()
                state.refreshSlideshowPointer()
                if state.isHibernating {
                    state.wakeUp()
                } else {
                    state.cancelHibernation()
                }

            }
        }
        // 当窗口失去焦点（用户切去了微信或看网页）：开始倒计时准备内存休眠。
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let window = notification.object as? NSWindow, window === hostingWindow {
                state.readingTracker.stopTracking(owner: ObjectIdentifier(state))
                state.slideshowPointerView?.hideMarker()
                state.scheduleHibernation()
            }
        }
        // 当用户在设置中改变了休眠时间：
        // 只有那些当前不在焦点（后台）的窗口，才需要用新时间重新启动一轮休眠倒计时。
        .onChange(of: features.ai) { _, enabled in
            if !enabled { uiState.isAIChatPresented = false }
        }
        .onChange(of: hibernationTimeoutStr) { _, _ in
            if let window = hostingWindow, !window.isKeyWindow {
                state.scheduleHibernation()
            }
        }
        .onAppear {
            // 如果第一次打开没有任何页面，启动自动恢复上次关闭前的窗口记忆系统
            if !AppState.hasAttemptedRestore && state.fileURL == nil {
                AppState.hasAttemptedRestore = true
                AppState.startRestoreChain(openWindow: { url in
                    NSApp.openSwiftUIWindow(for: url)
                })
            }
        }
    }

    // MARK: - PDF Viewing Container

    // [教程注释：ViewBuilder]
    // 当你需要在一个函数/属性里面写 if-else 来返回不同的视图时，必须加上 @ViewBuilder 标签。
    // 它允许你在内部像写普通代码一样堆叠组合不同的 UI 块。
    @ViewBuilder
    private var PDFContainerView: some View {
        VStack(spacing: 0) {

            // ZStack 会让所有组件像是“洋葱”一样，一层一层地在屏幕 Z 轴上叠起来。
            ZStack {
                if state.fileURL != nil {
                    // 如果有文件，加载真正的 PDF 引擎视图
                    PDFKitRepresentable(pdfView: state.pdfView, activeType: $state.activeType, inkColor: state.currentColor, selectedBatchID: state.selectedAnnotation?.userName)
                        .focusable()
                        .focusEffectDisabled()
                        .id(state.pdfViewId) // 绑定唯一ID强制系统刷新
                } else {
                    // 如果没文件，显示高大上的“暂无内容”界面
                    ContentUnavailableView {
                        Label(state.L("No PDF Opened"), systemImage: "doc.text.fill")
                    } description: {
                        Text(state.L("Open File Description"))
                    } actions: {
                        Button(state.L("Open File")) {
                            AppDelegate.openDocumentDialog()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                
                // [逻辑流程：假死状态蒙版]
                // 当进入省电/省内存休眠模式时，在最顶层铺设一层黑色的模糊玻璃效果 (UltraThinMaterial)。
                if state.isHibernating {
                    Color.black.opacity(0.4)
                        .background(.ultraThinMaterial)
                        .ignoresSafeArea()
                        // 任何对玻璃层的点击操作都会立刻解除休眠！
                        .onTapGesture {
                            state.wakeUp()
                        }
                    
                    VStack(spacing: 16) {
                        Image(systemName: "powersleep")
                            .font(.system(size: 64))
                            .foregroundColor(.white)
                        Text(state.L("Window Hibernating"))
                            .font(.title)
                            .foregroundColor(.white)
                        Text(state.L("Click anywhere to wake up and restore memory"))
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.8))
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if features.ai && uiState.isAIChatPresented {
                    AIChatView(state: state, uiState: uiState)
                        .transition(.move(edge: .bottom))
                        .zIndex(2)
                }
            }
            .overlay {
                if uiState.isSlideshowActive {
                    SlideshowPointerOverlay(state: state)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                            state.slideshowPointerView?.hideMarker()
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                            state.refreshSlideshowPointer()
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                            state.slideshowPointerView?.hideMarker()
                        }
                }
            }
            // 放映时让页面占满可用空间；退出放映后自动恢复状态栏。
            if state.fileURL != nil && !uiState.isSlideshowActive {
                HStack {
                    // 左侧字数统计
                    Group {
                        if let en = state.liveState.totalEnglishWords, let zh = state.liveState.totalChineseChars {
                            Text("\(zh) 中字 / \(en) 英文")
                        } else {
                            Text("计算字数中...")
                        }
                        
                        if let en = state.liveState.selectedEnglishWords, let zh = state.liveState.selectedChineseChars {
                            Text(" | 选中: \(zh) 中字 / \(en) 英文")
                        }
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)

                    if state.isPlacingTextBox {
                        Text(state.L("Text Box Placement Help"))
                            .font(.caption)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    Button {
                        state.save(immediate: true)
                    } label: {
                        Label(state.documentManager.saveIssue != nil ? "保存未完成" : (state.hasUnsavedChanges ? "待保存" : "保存标注"),
                              systemImage: state.documentManager.saveIssue != nil ? "exclamationmark.circle" : "doc.badge.arrow.up")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help(state.documentManager.saveIssue ?? "点击将标注保存到原 PDF；iCloud 同步由系统完成。")

                    if features.ai { AIAssistantControls(uiState: uiState) }
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Color(NSColor.windowBackgroundColor))
                .overlay(
                    Rectangle().frame(height: 1).foregroundColor(Color.gray.opacity(0.2)),
                    alignment: .top
                )
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // 翻页控件输入框独立拆分成一个组件视图，保持主代码的整洁
    private var pageNumberInput: some View {
        HStack(spacing: 2) {
            TextField("", text: $inputPageText)
                // 当用户在这个框里敲回车时触发
                .onSubmit {
                    if let page = Int(inputPageText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        // 先限制下界，再从页码转为索引，避免 Int.min 减一溢出。
                        state.goToPage(max(1, page) - 1, recordHistory: true)
                    }
                    inputPageText = String(state.liveState.currentPageIndex + 1)
                }
                // 当别人翻页时，文本框里的数字跟着变
                .onChange(of: state.liveState.currentPageIndex) { _, newIndex in
                    inputPageText = String(newIndex + 1)
                }
                .onAppear {
                    inputPageText = String(state.liveState.currentPageIndex + 1)
                }
                .multilineTextAlignment(.center)
                .frame(width: 32)
                .textFieldStyle(.roundedBorder)
            
            Text("/\(state.liveState.totalPageCount)")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize()
        }
        .padding(.trailing, 4)
    }

}

// [终极架构：隔离修饰器]
// 通过将整个庞大的 Toolbar 移入一个独立的 ViewModifier，我们将编译器推断的复杂度瞬间降为了 O(1)！
// 这个技巧是解决 SwiftUI "表达式过于复杂无法在合理时间内完成编译" 终极法宝，同时完美保留原生定制。
struct MacToolbarModifier: ViewModifier {
    @ObservedObject var state: AppState
    @ObservedObject var uiState: UIState
    let pageNumberInput: AnyView
    
    
    func body(content: Content) -> some View {
        content
            .mainToolbar(state: state, uiState: uiState, pageNumberInput: pageNumberInput)

    }
}
