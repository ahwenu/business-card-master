import Foundation

/// どの AI エージェントか。
enum AgentSource: String, Codable, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }
    var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        }
    }
}

struct UsageWindow: Codable, Equatable, Identifiable {
    var label: String
    var usedPercent: Double
    var resetsAt: Date?
    var id: String { label }

    init(label: String, usedPercent: Double, resetsAt: Date? = nil) {
        self.label = label
        self.usedPercent = max(0, min(100, usedPercent))
        self.resetsAt = resetsAt
    }

    var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }
    func isExpired(at date: Date = Date()) -> Bool { resetsAt.map { $0 <= date } ?? false }
    /// リセット時刻を過ぎていたら 0% 扱い
    func current(at date: Date = Date()) -> UsageWindow {
        isExpired(at: date) ? UsageWindow(label: label, usedPercent: 0, resetsAt: nil) : self
    }
}

struct AgentUsage: Codable, Equatable {
    var source: AgentSource
    var windows: [UsageWindow]
    var contextPercent: Double?
    var model: String?
    var updatedAt: Date
}

/// Mac 側が公開する、指示を受け付けられるプロジェクト（作業フォルダ）
