import Combine
import Foundation
import UIKit

/// Mac の Claude Code をグラスで見守る。許可待ちはダブルタップで許可、長押しで拒否。
/// 何もないときにタップすると、声で新しい指示を出せる。
@MainActor
final class CodeWatcher: ObservableObject {
    struct Event: Identifiable, Equatable {
        let id: String
        let seq: Int
        let type: String
        let title: String
        let detail: String
        let project: String
        let time: Date
        var status: String
        var digest: [String] = []

        var icon: String {
            switch type {
            case "approval": return status == "pending" ? "⚠" : (status == "allow" ? "✓" : "✕")
            case "done": return "✓"
            case "start": return "▶"
            default: return "•"
            }
        }
    }

    enum Screen: Equatable { case idle, approval(String), done(String), dictating, confirm(String) }

    @Published private(set) var events: [Event] = []
    @Published private(set) var running = false
    @Published private(set) var screen: Screen = .idle
    @Published private(set) var projects: [String] = []
    @Published var project: String = UserDefaults.standard.string(forKey: "cc.project") ?? "demo" {
        didSet { UserDefaults.standard.set(project, forKey: "cc.project") }
    }
    @Published var summarize = true
    @Published private(set) var connectionNote = ""

    let listener = Listener()
    private let glass = Glass.shared
    private let bridge = Bridge.shared
    private var since = 0
    private var loop: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var detailPage = 0

    var pending: [Event] { events.filter { $0.type == "approval" && $0.status == "pending" } }

    init() {
        listener.silenceSeconds = 1.6
        listener.onCommit = { [weak self] t in self?.dictated(t) }
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in self?.render() }
    }

    // MARK: 見守り

    func start() {
        guard !running else { return }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        render()
        loop = Task { [weak self] in
            await self?.loadProjects()
            while let self, self.running, !Task.isCancelled {
                await self.poll()
            }
        }
    }

    func stop() {
        running = false
        loop?.cancel()
        listener.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        glass.close()
    }

    private func loadProjects() async {
        if let j = try? await bridge.get("/cc/projects"), let list = j["projects"] as? [String] {
            projects = list
            if !list.contains(project), let first = list.first { project = first }
        }
    }

    private func poll() async {
        do {
            let j = try await bridge.get("/cc/events?since=\(since)", timeout: 35)
            connectionNote = ""
            let fresh = (j["events"] as? [[String: Any]] ?? []).compactMap(Self.event)
            let pendingIDs = Set((j["pending"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
            since = j["next"] as? Int ?? since
            // 締め切りを過ぎた許可待ちを片付ける
            for i in events.indices where events[i].status == "pending" && !pendingIDs.contains(events[i].id) {
                events[i].status = "timeout"
            }
            for ev in fresh { receive(ev) }
            if case .approval(let id) = screen, !pendingIDs.contains(id) { showNextOrIdle() }
        } catch {
            connectionNote = error.localizedDescription
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func receive(_ ev: Event) {
        if let i = events.firstIndex(where: { $0.id == ev.id }) { events[i] = ev } else { events.insert(ev, at: 0) }
        if events.count > 100 { events.removeLast(events.count - 100) }
        switch ev.type {
        case "approval" where ev.status == "pending":
            if case .dictating = screen { return }
            showApproval(ev)
        case "done":
            if case .approval = screen { return }
            showDone(ev)
            if summarize, ev.detail.count > 90 { Task { await digest(ev) } }
        case "notice":
            if screen == .idle { glass.showCard(title: "• \(ev.title) [\(ev.project)]", body: ev.detail, footer: "タップ: 指示を出す") }
        default:
            if screen == .idle { render() }
        }
    }

    private static func event(_ d: [String: Any]) -> Event? {
        guard let id = d["id"] as? String else { return nil }
        return Event(id: id, seq: d["seq"] as? Int ?? 0, type: d["type"] as? String ?? "",
                     title: d["title"] as? String ?? "", detail: d["detail"] as? String ?? "",
                     project: d["project"] as? String ?? "", time: Date(timeIntervalSince1970: d["time"] as? Double ?? 0),
                     status: d["status"] as? String ?? "")
    }

    /// 長い完了報告を Claude に 3 行へ縮めてもらう
    private func digest(_ ev: Event) async {
        do {
            let text = try await bridge.ask(
                "次は Claude Code の作業報告。スマートグラス用に、何をしたか・結果・次にやること を各16字以内の3行で。行頭記号なし。\n\n" + ev.detail,
                fast: true)
            let lines = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }.prefix(3)
            guard let i = events.firstIndex(where: { $0.id == ev.id }) else { return }
            events[i].digest = Array(lines)
            if case .done(let id) = screen, id == ev.id { showDone(events[i]) }
        } catch {}
    }

    // MARK: 判断

    func decide(_ id: String, allow: Bool) {
        if let i = events.firstIndex(where: { $0.id == id }) { events[i].status = allow ? "allow" : "deny" }
        glass.showRows([allow ? "✓ 許可しました" : "✕ 拒否しました"])
        Task {
            _ = try? await bridge.post("/cc/decision", ["id": id, "decision": allow ? "allow" : "deny"], timeout: 10)
            try? await Task.sleep(for: .milliseconds(700))
            showNextOrIdle()
        }
    }

    private func showNextOrIdle() {
        if let next = pending.last { showApproval(next) } else { screen = .idle; render() }
    }

    // MARK: 表示

    func render() {
        switch screen {
        case .idle:
            let last = events.first { $0.type == "done" }
            var rows = ["Claude Code 見守り中", "プロジェクト: \(project)"]
            if let p = pending.first { rows.append("⚠ 許可待ち \(pending.count) 件: \(p.title)") }
            if let last { rows.append("最後: ✓ " + (last.digest.first ?? last.detail)) }
            while rows.count < 7 { rows.append("") }
            rows.append("タップ: 声で指示")
            glass.showRows(rows)
        case .approval(let id):
            if let ev = events.first(where: { $0.id == id }) { showApproval(ev) }
        case .done(let id):
            if let ev = events.first(where: { $0.id == id }) { showDone(ev) }
        case .dictating:
            glass.showRows(["🎙 指示をどうぞ", "プロジェクト: \(project)", "", listener.partial, "", "", "", "長押し: やめる"])
        case .confirm(let text):
            glass.showCard(title: "この指示で実行しますか", body: text, footer: "ダブル:実行 長押し:取消")
        }
    }

    private func showApproval(_ ev: Event) {
        screen = .approval(ev.id)
        detailPage = 0
        var rows = ["⚠ 許可待ち [\(ev.project)]", ev.title]
        rows += Glass.wrap(ev.detail, columns: Glass.columns).prefix(4)
        while rows.count < 7 { rows.append("") }
        rows.append("ダブル:許可 長押し:拒否")
        glass.showRows(rows)
    }

    private func showDone(_ ev: Event) {
        screen = .done(ev.id)
        let body = ev.digest.isEmpty ? ev.detail : ev.digest.joined(separator: "\n")
        glass.showCard(title: "✓ 完了 [\(ev.project)]", body: body, footer: "タップ:閉じる")
    }

    // MARK: 声で指示

    func beginDictation() async {
        screen = .dictating
        render()
        await listener.start()
        if !listener.isRunning { screen = .idle; render() }
        listener.onPartial = { [weak self] t in
            guard let self, self.screen == .dictating else { return }
            self.glass.updateRow(3, t)
        }
    }

    private func dictated(_ text: String) {
        guard screen == .dictating else { return }
        listener.stop()
        screen = .confirm(text)
        render()
    }

    func run(_ text: String) {
        screen = .idle
        glass.showRows(["▶ Claude Code に送りました", text])
        Task {
            do {
                _ = try await bridge.post("/cc/run", ["project": project, "prompt": text], timeout: 15)
            } catch {
                glass.showCard(title: "送れませんでした", body: error.localizedDescription)
            }
        }
    }

    // MARK: グラスの操作

    private func gesture(_ g: GlassGesture) {
        switch (screen, g) {
        case (.approval(let id), .double): decide(id, allow: true)
        case (.approval(let id), .hold): decide(id, allow: false)
        case (.approval(let id), .tap):
            if let ev = events.first(where: { $0.id == id }) {
                detailPage += 1
                let wrapped = Glass.wrap(ev.detail, columns: Glass.columns)
                let start = (detailPage * 5) % max(1, wrapped.count)
                var rows = ["⚠ \(ev.title) 詳細"] + wrapped.dropFirst(start).prefix(5)
                while rows.count < 7 { rows.append("") }
                rows.append("ダブル:許可 長押し:拒否")
                glass.showRows(rows)
            }
        case (.done, _): screen = .idle; render()
        case (.idle, .tap): Task { await beginDictation() }
        case (.dictating, .hold): listener.stop(); screen = .idle; render()
        case (.dictating, .double): listener.commitNow()
        case (.confirm(let text), .double): run(text)
        case (.confirm, .hold): screen = .idle; render()
        default: break
        }
    }
}
