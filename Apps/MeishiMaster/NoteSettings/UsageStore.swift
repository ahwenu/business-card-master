import CloudKit
import Foundation

/// PetDeck と同じ iCloud コンテナ（プライベート DB の PetDeck ゾーン）から使用量を読む。
/// Mac 側の PetDeckAgent が Claude Code / Codex の使用量を固定 ID のレコードに書いている。
@MainActor
final class UsageStore: ObservableObject {
    static let containerID = "iCloud.com.ahwenu.petdeck"
    static let zoneName = "PetDeck"

    @Published private(set) var usages: [AgentSource: AgentUsage] = [:]
    @Published private(set) var lastFetched: Date?
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    private let database: CKDatabase?
    private let zoneID: CKRecordZone.ID
    private var timer: Timer?

    init() {
        zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        #if targetEnvironment(simulator) || !PETDECK_CLOUD
        database = nil
        errorMessage = "このビルドでは PetDeck の iCloud 連携は利用できません。"
        #else
        database = CKContainer(identifier: Self.containerID).privateCloudDatabase
        load(cached: UserDefaults.standard.data(forKey: "usage.cache"))
        #endif
    }

    func startAutoRefresh(interval: TimeInterval = 120) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        Task { await refresh() }
    }

    func stopAutoRefresh() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() async {
        guard let database, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let ids = AgentSource.allCases.map { CKRecord.ID(recordName: "usage-\($0.rawValue)", zoneID: zoneID) }
        do {
            let results = try await database.records(for: ids)
            var next: [AgentSource: AgentUsage] = [:]
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            for (_, result) in results {
                guard case .success(let record) = result,
                      let json = record["payload"] as? String,
                      let usage = try? decoder.decode(AgentUsage.self, from: Data(json.utf8)) else { continue }
                next[usage.source] = usage
            }
            usages = next
            lastFetched = Date()
            errorMessage = nil
            if let data = try? JSONEncoder().encode(Array(next.values)) {
                UserDefaults.standard.set(data, forKey: "usage.cache")
            }
        } catch let error as CKError {
            errorMessage = Self.describe(error)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func load(cached data: Data?) {
        guard let data, let list = try? JSONDecoder().decode([AgentUsage].self, from: data) else { return }
        usages = Dictionary(uniqueKeysWithValues: list.map { ($0.source, $0) })
    }

    private static func describe(_ error: CKError) -> String {
        switch error.code {
        case .notAuthenticated: "iCloud にサインインしていません。設定アプリで iCloud にサインインしてください。"
        case .zoneNotFound, .unknownItem: "使用量のデータがまだありません。Mac で PetDeckAgent が動いているか確認してください。"
        case .networkUnavailable, .networkFailure: "ネットワークに接続できません"
        case .permissionFailure: "iCloud コンテナにアクセスできません（署名設定を確認）"
        default: error.localizedDescription
        }
    }

    // MARK: グラス表示用の文字列

    /// 「Claude 5h 残り 62%」のような短い行
    func glassLines() -> [String] {
        var lines: [String] = []
        for source in AgentSource.allCases {
            guard let usage = usages[source] else { continue }
            for window in usage.windows.prefix(2) {
                let w = window.current()
                lines.append("\(source.shortName) \(w.label) 残\(Int(w.remainingPercent.rounded()))%")
            }
        }
        return lines
    }
}
