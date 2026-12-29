import SwiftUI

// MARK: - 独立原生手绘按钮（带滑块下拉）
struct DrawButtonView: View {
    @ObservedObject var state: AppState
    @State private var isShowingPopover = false
    
    var body: some View {
        Button(action: {
            if state.activeType == .ink {
                // 如果已经是画笔状态，再次点击弹出粗细调节菜单
                isShowingPopover.toggle()
            } else {
                // 如果不是画笔状态，切换到画笔
                state.activeType = .ink
            }
        }) {
            Label(state.L("Draw"), systemImage: "scribble.variable")
                .foregroundColor(state.activeType == .ink ? .accentColor : .primary)
        }
        .popover(isPresented: $isShowingPopover) {
            VStack {
                Text(state.L("Line Weight") + ": \(String(format: "%.1f", state.currentLineWidth))")
                    .font(.caption)
                // 只修改新笔迹的默认宽度；已提交笔迹的几何和原生附件保持一致。
                Slider(value: $state.currentLineWidth, in: CGFloat(AnnotationDefaults.lineWidthRange.lowerBound)...CGFloat(AnnotationDefaults.lineWidthRange.upperBound), step: 0.5)
                    .frame(width: 150)
            }
            .padding()

        }
    }
}
