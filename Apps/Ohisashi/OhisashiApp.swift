import SwiftUI
import SaberaIOSBridge

@main
struct OhisashiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store: PeopleStore
    @StateObject private var engine: RecallEngine

    init() {
        Glass.bootstrap()
        let store = PeopleStore()
        _store = StateObject(wrappedValue: store)
        _engine = StateObject(wrappedValue: RecallEngine(store: store))
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                LiveView().tabItem { Label("会話", systemImage: "person.wave.2") }
                PeopleListView().tabItem { Label("人物帳", systemImage: "person.crop.rectangle.stack") }
                SettingsView().tabItem { Label("設定", systemImage: "gearshape") }
            }
            .tint(Brew.caramel)
            .environmentObject(store)
            .environmentObject(engine)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { SaberaIOS.onAppActivated() }
        }
    }
}

// MARK: - 会話（待ち受け）

struct LiveView: View {
    @EnvironmentObject var engine: RecallEngine
    @State private var testText = "お久しぶりです、佐藤さん"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GlassStatusCard()
                    LensMirror(placeholder: "「お久しぶりです ○○さん」と話しかけると、こことグラスに相手の情報が出ます")
                    ListeningBar(listener: engine.listener)
                    Text(engine.status).font(.subheadline).foregroundStyle(.secondary)
                    if let e = engine.listener.error { Text(e).font(.caption).foregroundStyle(.red) }

                    Button {
                        Task { engine.listener.isRunning ? engine.stop() : await engine.start() }
                    } label: {
                        Label(engine.listener.isRunning ? "待ち受けを止める" : "待ち受けを始める",
                              systemImage: engine.listener.isRunning ? "stop.fill" : "ear")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(engine.listener.isRunning ? .red : Brew.caramel)

                    GroupBox("グラスでの操作") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("・タップ: 詳しく → X → 戻る")
                            Text("・ダブルタップ: 会話メモ開始／終了（Claude が要約して保存）")
                            Text("・長押し: 閉じて待機に戻る")
                        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    }

                    GroupBox("声を使わずに試す") {
                        HStack {
                            TextField("お久しぶりです、○○さん", text: $testText).textFieldStyle(.roundedBorder)
                            Button("試す") { engine.simulate(testText) }.buttonStyle(.bordered)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("おひさし")
        }
    }
}

// MARK: - 人物帳

struct PeopleListView: View {
    @EnvironmentObject var store: PeopleStore
    @State private var editing: Person?
    @State private var importing = false
    @State private var query = ""

    var filtered: [Person] {
        query.isEmpty ? store.people : store.people.filter { p in
            p.callNames.contains { $0.localizedCaseInsensitiveContains(query) } || p.org.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered) { p in
                    Button { editing = p } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(p.displayName).font(.headline)
                                if !p.x.isEmpty { Text("@\(p.x)").font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                if let s = p.sinceText { Text(s).font(.caption2).foregroundStyle(.secondary) }
                            }
                            Text([p.org, p.role, p.met].filter { !$0.isEmpty }.joined(separator: " ・ "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .onDelete { idx in
                    let ids = idx.map { filtered[$0].id }
                    store.people.removeAll { ids.contains($0.id) }
                }
            }
            .searchable(text: $query, prompt: "名前・会社で検索")
            .navigationTitle("人物帳 \(store.people.count)人")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("1人追加", systemImage: "person.badge.plus") { editing = Person(name: "") }
                        Button("メモから取り込む（Claude）", systemImage: "sparkles") { importing = true }
                    } label: { Image(systemName: "plus") }
                }
            }
            .sheet(item: $editing) { p in PersonEditor(person: p) }
            .sheet(isPresented: $importing) { ImportView() }
        }
    }
}

struct PersonEditor: View {
    @EnvironmentObject var store: PeopleStore
    @Environment(\.dismiss) private var dismiss
    @State var person: Person
    @State private var topicsText = ""
    @State private var aliasesText = ""
    @State private var hasLastMet = false

    var body: some View {
        NavigationStack {
            Form {
                Section("名前") {
                    TextField("名前（例: 佐藤 美咲）", text: $person.name)
                    TextField("読み（ひらがな）", text: $person.reading)
                    TextField("呼び方（カンマ区切り）", text: $aliasesText)
                }
                Section("どんな人") {
                    TextField("所属", text: $person.org)
                    TextField("役割", text: $person.role)
                    TextField("どこで知り合ったか", text: $person.met)
                    Toggle("前回会った日", isOn: $hasLastMet)
                    if hasLastMet {
                        DatePicker("日付", selection: Binding(get: { person.lastMet ?? Date() }, set: { person.lastMet = $0 }),
                                   displayedComponents: .date)
                    }
                    TextField("話題（カンマ区切り）", text: $topicsText, axis: .vertical)
                    TextField("メモ", text: $person.notes, axis: .vertical).lineLimit(3...8)
                }
                Section {
                    TextField("ユーザー名（@なし）", text: $person.x)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !person.xDigest.isEmpty { Text(person.xDigest).font(.caption).foregroundStyle(.secondary) }
                } header: { Text("X") } footer: {
                    Text("Mac のブリッジが非公式の X ツールで最近の投稿を確かめ、要約に混ぜます。")
                }
                if !person.brief.isEmpty {
                    Section("グラスに出す要約（Claude）") {
                        ForEach(person.brief, id: \.self) { Text($0) }
                        Button("作り直す") { person.brief = []; person.briefAt = nil }
                    }
                }
                if !person.memos.isEmpty {
                    Section("会話メモ") {
                        ForEach(person.memos.reversed()) { m in
                            VStack(alignment: .leading) {
                                Text(Person.dateFormatter.string(from: m.date)).font(.caption).foregroundStyle(.secondary)
                                Text(m.summary)
                            }
                        }
                    }
                }
            }
            .navigationTitle(person.name.isEmpty ? "新しい人" : person.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        person.topics = split(topicsText)
                        person.aliases = split(aliasesText)
                        if !hasLastMet { person.lastMet = nil }
                        person.x = person.x.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
                        store.upsert(person)
                        dismiss()
                    }
                    .disabled(person.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                topicsText = person.topics.joined(separator: ", ")
                aliasesText = person.aliases.joined(separator: ", ")
                hasLastMet = person.lastMet != nil
            }
        }
    }

    private func split(_ s: String) -> [String] {
        s.split(whereSeparator: { ",、\n".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// 名刺の文字、イベントの参加者メモ、SNS のプロフィールなどを貼ると、Claude が人物帳の形にする
struct ImportView: View {
    @EnvironmentObject var store: PeopleStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("例: 佐藤さん。鯖江のメガネ工房のデザイナー。去年のハッカソンで同じチーム。X は @misaki_xxx。犬を飼っている…",
                              text: $text, axis: .vertical).lineLimit(8...20)
                } footer: {
                    Text("何人分でも、形式はばらばらでも構いません。Mac の Claude が名前・所属・出会い・話題・X に分けて登録します。")
                }
                if let message { Section { Text(message) } }
            }
            .navigationTitle("メモから取り込む")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "取り込み中…" : "取り込む") { Task { await run() } }.disabled(busy || text.isEmpty)
                }
            }
        }
    }

    private func run() async {
        busy = true
        defer { busy = false }
        do {
            let obj = try await Bridge.shared.askJSON(
                "次のメモから人物を取り出して JSON 配列で返して。各要素: " +
                "{\"name\":\"\",\"reading\":\"ひらがな\",\"aliases\":[],\"org\":\"\",\"role\":\"\",\"met\":\"\",\"lastMet\":\"YYYY-MM-DD か null\",\"topics\":[],\"notes\":\"\",\"x\":\"@なしのユーザー名\"}\n" +
                "分からない項目は空にする。読みは名前から推定してよい。\n\n" + text,
                system: "JSON 配列だけを返す。")
            let list = obj as? [[String: Any]] ?? []
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            for d in list {
                var p = Person(name: d["name"] as? String ?? "")
                guard !p.name.isEmpty else { continue }
                p.reading = d["reading"] as? String ?? ""
                p.aliases = d["aliases"] as? [String] ?? []
                p.org = d["org"] as? String ?? ""
                p.role = d["role"] as? String ?? ""
                p.met = d["met"] as? String ?? ""
                p.lastMet = (d["lastMet"] as? String).flatMap { f.date(from: $0) }
                p.topics = d["topics"] as? [String] ?? []
                p.notes = d["notes"] as? String ?? ""
                p.x = (d["x"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
                store.upsert(p)
            }
            message = "\(list.count) 人を取り込みました"
            if !list.isEmpty { text = "" }
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - 設定

struct SettingsView: View {
    @EnvironmentObject var engine: RecallEngine
    @ObservedObject var bridge = Bridge.shared

    var body: some View {
        NavigationStack {
            Form {
                Section("聞き取り") {
                    MicSourcePicker(listener: engine.listener)
                    Toggle("「はじめまして」の相手を自動で登録", isOn: $engine.autoRegisterFirstMeet)
                }
                BridgeSettingsSection()
                Section("合言葉") {
                    Text("お久しぶりです ○○さん / はじめまして ○○さん")
                    Text("「○○さん、お久しぶりです」のように名前が先でも反応します。").font(.caption).foregroundStyle(.secondary)
                }
                Section { Text("2026 AHWENU'S COFFEE").font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle("設定")
        }
    }
}
