import Foundation

struct ConversationMemo: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var summary: String
}

/// 名刺一覧の 1 人
struct Person: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    /// 読み（ひらがな）。音声認識の表記ゆれ対策に使う
    var reading: String = ""
    /// あだ名・呼び方（「つばさ」「ネコさん」など）
    var aliases: [String] = []
    var org: String = ""
    var role: String = ""
    /// どこで・どう知り合ったか
    var met: String = ""
    var lastMet: Date?
    var topics: [String] = []
    var notes: String = ""
    /// X のユーザー名（@ なし）
    var x: String = ""
    var memos: [ConversationMemo] = []
    /// Claude が作ったグラス用の要約（キャッシュ）
    var brief: [String] = []
    var briefAt: Date?
    struct XProfile: Codable, Hashable {
        let name: String
        let bio: String
        var png: Data?
        var imageDate: Date?
    }
    var xProfile: XProfile?
    /// X 以外の顔写真（connpass などのアイコン）。PNG/JPEG
    var photo: Data?
    var xDigest: String = ""
    var xDigestAt: Date?
    var hasFreshSummary: Bool {
        guard let date = xDigestAt, !xDigest.isEmpty else { return false }
        return (0..<86_400).contains(Date().timeIntervalSince(date))
    }

    var displayName: String { name.isEmpty ? "（名前なし）" : name }

    /// 照合に使う呼び名すべて
    var callNames: [String] {
        var out = [name, reading] + aliases
        if let profile = xProfile { out += [profile.name, x] }
        // 姓だけ・名だけでも呼ばれる
        for part in name.split(whereSeparator: { $0 == " " || $0 == "　" }) { out.append(String(part)) }
        for part in reading.split(whereSeparator: { $0 == " " || $0 == "　" }) { out.append(String(part)) }
        return out.filter { !$0.isEmpty }
    }

    /// Claude に渡す・画面に出す要点
    var exportForAI: [String: Any] {
        var d: [String: Any] = ["名前": name]
        if !reading.isEmpty { d["読み"] = reading }
        if !org.isEmpty { d["所属"] = org }
        if !role.isEmpty { d["役割"] = role }
        if !met.isEmpty { d["出会い"] = met }
        if let lastMet { d["前回会った日"] = Self.dateFormatter.string(from: lastMet) }
        if !topics.isEmpty { d["話題"] = topics }
        if !notes.isEmpty { d["メモ"] = notes }
        if !memos.isEmpty {
            d["会話メモ"] = memos.suffix(3).map { "\(Self.dateFormatter.string(from: $0.date)): \($0.summary)" }
        }
        return d
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "yyyy/M/d"
        return f
    }()

    /// 「3か月ぶり」のような言い方
    var sinceText: String? {
        guard let lastMet else { return nil }
        let days = Calendar.current.dateComponents([.day], from: lastMet, to: Date()).day ?? 0
        switch days {
        case ..<1: return "今日も会った"
        case 1..<14: return "\(days)日ぶり"
        case 14..<60: return "\(days / 7)週間ぶり"
        case 60..<730: return "\(days / 30)か月ぶり"
        default: return "\(days / 365)年ぶり"
        }
    }
}

@MainActor
final class PeopleStore: ObservableObject {
    @Published var people: [Person] = [] { didSet { save() } }

    /// 名刺一覧の目のマークが斜線（一部だけ表示）のときの設定キー
    static let limitedKey = "meishi.people.limited"
    /// 目のマークが斜線のときも表示・参照する人（名刺の ID）。この端末の中にだけ保存する
    static let alwaysShownKey = "meishi.people.alwaysShown"
    @Published private(set) var alwaysShown: Set<String> = Set(UserDefaults.standard.stringArray(forKey: PeopleStore.alwaysShownKey) ?? [])

    func isAlwaysShown(_ p: Person) -> Bool { alwaysShown.contains(p.id.uuidString) }

    func setAlwaysShown(_ p: Person, _ on: Bool) {
        if on { alwaysShown.insert(p.id.uuidString) } else { alwaysShown.remove(p.id.uuidString) }
        UserDefaults.standard.set(Array(alwaysShown), forKey: Self.alwaysShownKey)
    }

    /// 目のマークが斜線になっているか
    var limited: Bool { UserDefaults.standard.bool(forKey: Self.limitedKey) }

    /// 名刺一覧で見えている人だけ。会話タブ（合言葉・候補・会話モード・聞き取りのヒント）はこれだけを参照する
    var reachable: [Person] {
        limited ? people.filter(isAlwaysShown) : people
    }

    /// Documents/always-shown.json（X のアカウント名か名前の配列）があれば、その人を「常に表示」にして消す。
    /// 端末ごとの設定なので、名前をコードに書かずに入れるための入口
    func importAlwaysShown() {
        let file = URL.documentsDirectory.appending(path: "always-shown.json")
        guard let data = try? Data(contentsOf: file),
              let keys = try? JSONDecoder().decode([String].self, from: data) else { return }
        let wanted = Set(keys.map { $0.lowercased() })
        for p in people where wanted.contains(p.x.lowercased()) || wanted.contains(p.name.lowercased()) {
            setAlwaysShown(p, true)
        }
        try? FileManager.default.removeItem(at: file)
    }

    private let url: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("people.json")
    }()

    init() {
        if let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder.iso.decode([Person].self, from: data) {
            people = list
        } else {
            people = Self.samples
        }
        importPending()
        importAlwaysShown()
    }

    /// Documents/people-import.json があれば名刺一覧に足す（Mac から devicectl で置く）。同じ人（X か名前が同じ）は書き足す。
    func importPending() {
        let file = URL.documentsDirectory.appending(path: "people-import.json")
        guard let data = try? Data(contentsOf: file),
              let incoming = try? JSONDecoder.iso.decode([Person].self, from: data) else { return }
        var list = people
        for new in incoming {
            if let i = list.firstIndex(where: { (!new.x.isEmpty && $0.x.lowercased() == new.x.lowercased()) || $0.name == new.name }) {
                var p = list[i]
                if p.x.isEmpty { p.x = new.x }
                if p.met.isEmpty { p.met = new.met }
                if p.reading.isEmpty { p.reading = new.reading }
                for a in new.aliases where !p.aliases.contains(a) && a != p.name { p.aliases.append(a) }
                for t in new.topics where !p.topics.contains(t) { p.topics.append(t) }
                for line in new.notes.split(separator: "\n").map(String.init) where !p.notes.contains(line) {
                    p.notes += (p.notes.isEmpty ? "" : "\n") + line
                }
                if new.xProfile?.png != nil || p.xProfile == nil { p.xProfile = new.xProfile ?? p.xProfile }
                if !new.xDigest.isEmpty { p.xDigest = new.xDigest; p.xDigestAt = new.xDigestAt }
                if new.photo != nil { p.photo = new.photo }
                list[i] = p
            } else {
                list.append(new)
            }
        }
        people = list
        try? FileManager.default.removeItem(at: file)
    }

    #if DEBUG
    func registerFamitsu() {
        let file = URL.documentsDirectory.appending(path: "famitsu-public-profile.json")
        let imported = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder.iso.decode(Person.self, from: $0) }
        if let old = people.first(where: { $0.x.lowercased() == "famitsu" }) {
            if old.name == "動作検証", old.org == "名刺テスト" {
                update(old.id) {
                    $0.name = "ファミ通.com"
                    $0.org = "ゲーム情報サイト"
                    $0.reading = "ふぁみつう"
                    $0.aliases = ["ファミ通"]
                }
            }
        } else {
            upsert(Person(name: "ファミ通.com", reading: "ふぁみつう", aliases: ["ファミ通"],
                          org: "ゲーム情報サイト", x: "famitsu"))
        }
        guard let imported, imported.x == "famitsu", let profile = imported.xProfile,
              let id = people.first(where: { $0.x.lowercased() == "famitsu" })?.id else { return }
        update(id) {
            if ($0.xProfile?.imageDate ?? .distantPast) < (profile.imageDate ?? .distantPast) {
                $0.xProfile = profile
            }
            if ($0.xDigestAt ?? .distantPast) < (imported.xDigestAt ?? .distantPast) {
                $0.xDigestAt = imported.xDigestAt
                $0.xDigest = imported.xDigest
            }
        }
        try? FileManager.default.removeItem(at: file)
    }
    #endif

    private func save() {
        if let data = try? JSONEncoder.iso.encode(people) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func upsert(_ p: Person) {
        if let i = people.firstIndex(where: { $0.id == p.id }) {
            var updated = p
            if people[i].x != p.x {
                updated.xProfile = nil
                updated.xDigest = ""
                updated.xDigestAt = nil
                updated.brief = []
                updated.briefAt = nil
            }
            if people[i].x == p.x {
                updated.xProfile = people[i].xProfile
                updated.xDigest = people[i].xDigest
                updated.xDigestAt = people[i].xDigestAt
            }
            people[i] = updated
        } else { people.insert(p, at: 0) }
    }

    func person(_ id: UUID) -> Person? { people.first { $0.id == id } }

    func update(_ id: UUID, _ body: (inout Person) -> Void) {
        guard let i = people.firstIndex(where: { $0.id == id }) else { return }
        body(&people[i])
    }

    struct Match { let person: Person; let score: Double }

    /// 聞き取った名前に近い人を、近い順に返す
    func match(_ heard: String) -> [Match] {
        let key = heard.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return [] }
        return reachable.map { p in
            Match(person: p, score: p.callNames.map { NameMatcher.similarity(key, $0) }.max() ?? 0)
        }
        .filter { $0.score > 0.3 }
        .sorted { $0.score > $1.score }
    }

    static let samples: [Person] = [
        Person(name: "佐藤 美咲", reading: "さとう みさき", aliases: ["みさきさん"], org: "鯖江メガネ工房", role: "デザイナー",
               met: "2025年秋の鯖江ハッカソンで同じチーム", lastMet: Calendar.current.date(byAdding: .month, value: -4, to: Date()),
               topics: ["チタンフレームの新作", "愛犬のコーギー（名前はモカ）", "金沢に引っ越し予定"],
               notes: "コーヒーはエチオピアの浅煎りが好き。次に会ったら新作フレームの話を聞く約束。"),
        Person(name: "山本 健太", reading: "やまもと けんた", aliases: ["ケンタさん"], org: "XR スタートアップ", role: "CTO",
               met: "xR Tech Tokyo の LT 会で登壇を聞いた", lastMet: Calendar.current.date(byAdding: .month, value: -9, to: Date()),
               topics: ["Unity から WebXR へ移行中", "フルマラソン完走（3時間台）"],
               notes: "採用で困っていると言っていた。娘さんが小学校に入学。"),
        Person(name: "高橋 ゆい", reading: "たかはし ゆい", org: "フリーランス", role: "iOS エンジニア",
               met: "connpass の勉強会で隣の席", lastMet: Calendar.current.date(byAdding: .year, value: -1, to: Date()),
               topics: ["SwiftUI のアニメーション", "サウナ巡り"],
               notes: "個人アプリでApp Storeランキング入り。"),
    ]
}

extension JSONDecoder {
    static let iso: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

extension JSONEncoder {
    static let iso: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }()
}
