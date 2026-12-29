import Foundation
import PDFKit
import os

extension Logger {
    nonisolated static let view = Logger(subsystem: "com.tau.SimPleview", category: "View")
}

/// 应用级选项；翻译字典位于 Localization.swift，编辑历史动作位于 UndoAction.swift。
enum AppLanguage: String, CaseIterable {
    case zh, en

    var locale: Locale { Locale(identifier: self == .zh ? "zh_Hans_CN" : "en_US") }
    
    // [核心概念：计算属性]
    // 这不是一个普通的变量，而是计算属性 (Computed Property)。它不占用额外的内存存储，每次调用都会实时走 switch 逻辑返回结果。
    var displayName: String {
        switch self {
        case .zh: return "中文"
        case .en: return "English"
        }
    }
}

/// 内存偏好同时决定渲染质量和后台缓存行为。
enum MemoryMode: String, CaseIterable {
    case performance, saving
    
    var displayName: String {
        switch self {
        case .performance: return L.s("Performance", AppLanguage(rawValue: UserDefaults.standard.string(forKey: "appLanguage") ?? "zh") ?? .zh)
        case .saving: return L.s("Saving", AppLanguage(rawValue: UserDefaults.standard.string(forKey: "appLanguage") ?? "zh") ?? .zh)
        }
    }
    
    // 直接读取偏好，避免更新通知和后台读取共用一把锁。
    nonisolated static var current: MemoryMode {
        let raw = UserDefaults.standard.string(forKey: "memoryMode") ?? "saving"
        return MemoryMode(rawValue: raw) ?? .saving
    }
    
    var interpolationQuality: PDFInterpolationQuality { self == .performance ? .high : .none }
    var pageShadowsEnabled: Bool { self == .performance }
    var delaysNavigationJumps: Bool { self == .saving }
    var suspendsPageCacheWhenIdle: Bool { self == .saving }
}

/// [教程注释：标注类型]
/// 统一定义 App 支持的所有 PDF 标注类型，避免在代码里写死字符串（Magic Strings）。
enum AnnotationType: String, CaseIterable {
    case none, highlight, underline, strikeout, ink
}

/// PDF 页面护眼背景色枚举
enum PDFPageBackgroundColor: Int, CaseIterable, Codable {
    case `default` = 0
    case green = 1
    case yellow = 2
    case black = 3
}

/// [教程注释：搜索结果模型]
/// 遵循 `Identifiable` 协议：这是 SwiftUI 列表 (List/ForEach) 所必须的，要求每一项都有一个唯一标识符 `id`。
/// 遵循 `Equatable` 协议：使得我们可以直接用 `==` 判断两个搜索结果是否完全相同。
struct SearchMatch: Identifiable, Equatable {
    let id = UUID()
    // [极限内存优化：斩断强引用]
    // 移除了原生 `PDFSelection` 对象。因为 `PDFSelection` 会强引用 `PDFPage`，导致多达几百个搜索结果所在的 PDF 页面全部驻留内存。
    // 现在完全使用轻量级的纯数值数据结构（页码+坐标）进行通讯，内存消耗趋近于 0。
    let boundsArray: [CGRect] 
    let pageIndex: Int
    let context: String
    
    // [核心概念：自定义相等性]
    // 实现了 Equatable 协议的具体判定规则：只要两个结果的 UUID 相同，就认为是同一个结果。
    static func == (lhs: SearchMatch, rhs: SearchMatch) -> Bool { lhs.id == rhs.id }
}
