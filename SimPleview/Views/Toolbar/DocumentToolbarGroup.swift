import AppKit
import SwiftUI

/// 专门负责文档全局操作的工具栏组件（包括旋转、对比、浏览器打开、幻灯片、侧边栏切换等）
struct DocumentToolbarGroup: CustomizableToolbarContent {
    @ObservedObject var state: AppState
    @ObservedObject var uiState: UIState
    @AppStorage(SlideshowPointerStyle.preferenceKey) private var slideshowPointer = SlideshowPointerStyle.off
    @State private var showsPointerOptions = false

    private var signaturePresentation: Binding<Bool> {
        Binding(get: { uiState.isShowingSignaturePopover }, set: { [weak uiState] presented in
            guard let uiState, uiState.isShowingSignaturePopover != presented else { return }
            // SwiftUI 会在布局时写回浮窗的显隐状态。下一轮再发布真实变化，
            // 避免工具栏重建与浮窗关闭发生在同一轮视图更新中。
            DispatchQueue.main.async { [weak uiState] in
                guard let uiState, uiState.isShowingSignaturePopover != presented else { return }
                uiState.isShowingSignaturePopover = presented
            }
        })
    }
    
    var body: some CustomizableToolbarContent {
        // 独立原生手绘按钮（带滑块下拉）
        ToolbarItem(id: "Draw", placement: .primaryAction) {
            DrawButtonView(state: state)
                .disabled(state.fileURL == nil)
        }

        // 签名按钮
        ToolbarItem(id: "Signature", placement: .primaryAction) {
            Button(action: {
                uiState.isShowingSignaturePopover.toggle()
            }) {
                Label(state.L("Signature"), systemImage: "signature")
            }
            .help(state.L("Add Signature"))
            .disabled(state.fileURL == nil)
            .popover(isPresented: signaturePresentation, arrowEdge: .top) {
                SignaturePopoverView(state: state, uiState: uiState)
            }
        }
        ToolbarItem(id: "FormFilling", placement: .primaryAction) {
            FormToolsButton(state: state)
        }
        ToolbarItem(id: "RotateLeft", placement: .primaryAction) {
            Button(action: { state.rotateSelectedPagesLeft() }) {
                Label(state.L("Rotate Left"), systemImage: "rotate.left") 
            }
            .disabled(state.fileURL == nil)
        }
        
        ToolbarItem(id: "Compare", placement: .primaryAction) {
            Button(action: { state.openCompareWindow() }) { 
                Label(state.L("Comparison"), systemImage: "document.on.document") 
            }
            .disabled(state.fileURL == nil)
        }
        
        ToolbarItem(id: "Browser", placement: .primaryAction) {
            Button(action: { state.openInBrowser() }) { 
                Label(state.L("Browser"), systemImage: "safari") 
            }
            .disabled(state.fileURL == nil)
        }
        
        ToolbarItem(id: "Slideshow", placement: .primaryAction) {
            Button {
                if NSApp.currentEvent?.modifierFlags.contains(.option) == true || NSEvent.modifierFlags.contains(.option) {
                    showsPointerOptions.toggle()
                } else {
                    showsPointerOptions = false
                    uiState.isSlideshowActive.toggle()
                }
            } label: {
                Label(uiState.isSlideshowActive ? state.L("Exit Slideshow") : state.L("Enter Slideshow"), systemImage: uiState.isSlideshowActive ? "pause.circle.fill" : "play.circle") 
            }
            .disabled(state.fileURL == nil)
            .help(state.L("Slideshow Pointer Toolbar Help"))
            .popover(isPresented: $showsPointerOptions, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(SlideshowPointerStyle.allCases, id: \.self) { style in
                        Button {
                            state.selectSlideshowPointer(style)
                            showsPointerOptions = false
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark").opacity(slideshowPointer == style ? 1 : 0)
                                Text(state.L(style.title))
                                Spacer(minLength: 12)
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(10)
            }
        }
        
        ToolbarItem(id: "Finder", placement: .primaryAction) {
            Button(action: { state.revealInFinder() }) { 
                Label(state.L("Finder"), systemImage: "folder") 
            }
            .disabled(state.fileURL == nil)
        }
        
        ToolbarItem(id: "RightSidebar", placement: .primaryAction) {
            Button(action: { uiState.toggleRightSidebar(state: state) }) {
                Label(state.L("Right Column"), systemImage: "sidebar.right")
                    .symbolVariant(uiState.showRightSidebar ? .fill : .none)
            }
            .disabled(state.fileURL == nil)
        }
    }
}
