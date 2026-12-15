import Foundation

struct ConversationMemo: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var summary: String
}

/// 人物帳の 1 人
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
    var xDigest: String = ""

    var displayName: String { name.isEmpty ? "（名前なし）" : name }

    /// 照合に使う呼び名すべて
    var callNames: [String] {
        var out = [name, reading] + aliases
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
    }

    private func save() {
        if let data = try? JSONEncoder.iso.encode(people) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func upsert(_ p: Person) {
        if let i = people.firstIndex(where: { $0.id == p.id }) { people[i] = p } else { people.insert(p, at: 0) }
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
        return people.map { p in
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
