import SwiftUI
import SaberaIOSBridge

@main
struct MeishiMasterApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store: PeopleStore
    @StateObject private var engine: RecallEngine

    @StateObject private var settings = GlassSession()
    @StateObject private var navigator = Navigator()
    @StateObject private var voice = VoiceController()
    @StateObject private var ai = AISettings()
    @AppStorage("usage.showTab") private var usage = false

    init() {
        Glass.bootstrap()
        let store = PeopleStore()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-registerFamitsu") { store.registerFamitsu() }
        #endif
        _store = StateObject(wrappedValue: store)
        _engine = StateObject(wrappedValue: RecallEngine(store: store))
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $navigator.tab) {
                LiveView().tabItem { Label("会話", systemImage: "person.wave.2") }.tag("connect")
                PeopleListView().tabItem { Label("人物帳", systemImage: "person.crop.rectangle.stack") }.tag("people")
                SettingsView().tabItem { Label("設定", systemImage: "gearshape") }.tag("settings")
                if usage {
                    UsageView().environmentObject(settings.usage)
                        .tabItem { Label("使用量", systemImage: "chart.bar") }.tag("usage")
                }
            }
            .onAppear { settings.bind(engine, voice, ai, navigator) }
            .environmentObject(settings)
            .environmentObject(voice)
            .environmentObject(ai)
            .environmentObject(navigator)
            .tint(Brew.caramel)
            .environmentObject(store)
            .environmentObject(engine)
            .task(id: scenePhase == .active ? store.people.map { $0.id.uuidString + $0.x } : []) {
                if scenePhase == .active { await engine.prefetch() }
            }
            .task(id: scenePhase == .active ? store.people.map(\.x) : []) {
                if scenePhase == .active { await engine.prefetchIcons() }
            }
            #if DEBUG && targetEnvironment(simulator)
            .task { await engine.verifyCard() }
            .task {
                guard ProcessInfo.processInfo.arguments.contains("-verifySettings") else { return }
                navigator.open("settings")
                let original = settings.viewport
                let pitch = settings.textPitch
                settings.textPitch = 60
                settings.viewport = .init(offsetX: 500, offsetY: 500, scalePercent: 40)
                let rows = Array(repeating: "名刺情報を小さい領域でも確認できます", count: 8)
                let pages = settings.layout(rows)
                assert(pages.flatMap { $0 }.joined() == rows.joined() && pages.allSatisfy { $0.count <= 2 })
                assert(settings.viewport.offsetX + settings.viewport.width == 576)
                settings.viewport = original
                settings.textPitch = pitch
                @MainActor func snapshot(_ name: String) async {
                    try? await Task.sleep(for: .milliseconds(1050))
                    guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.keyWindow else { return }
                    let shot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                    }
                    try? shot.pngData()?.write(to: URL.documentsDirectory.appending(path: "qa-\(name).png"))
                }
                await snapshot("root")
                for (page, count) in [("display",3),("voice",4),("ai",3),("adjust",2),("gestures",1),("recall",1)] {
                    navigator.openSettings(page)
                    await snapshot(page + "0")
                    for index in 1..<count {
                        NotificationCenter.default.post(name: .init("VerifyPane"), object: index)
                        await snapshot(page + String(index))
                    }
                }
                voice.executeSpoken("人物帳")
                assert(navigator.tab == "people")
                voice.executeSpoken("設定")
                assert(navigator.tab == "settings")
                await snapshot("done")
                for _ in 0..<12 { Glass.shared.gestures.send(.tap) }
                navigator.openSettings("gestures")
                await snapshot("log")
                settings.clearGestures()
                navigator.open("settings")
            }
            #elseif DEBUG
            .task { await engine.presentRegisteredCard() }
            #endif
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
    @State private var showOperations = false

    var body: some View {
        // ページ全体はスクロールさせない。長いものは枠の中でスクロールする
        LiveContent(engine: engine, conversation: engine.conversation, testText: $testText)
            .navigationTitle("名刺マスター")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("グラスでの操作", systemImage: "info.circle") { showOperations = true }
                }
            }
            .sheet(isPresented: $showOperations) { GlassOperationsSheet() }
            .embedInNavigation()
    }
}

private struct LiveContent: View {
    @ObservedObject var engine: RecallEngine
    @ObservedObject var conversation: ConversationMode
    @ObservedObject var listener: Listener
    @ObservedObject var glass = Glass.shared
    @Binding var testText: String

    init(engine: RecallEngine, conversation: ConversationMode, testText: Binding<String>) {
        self.engine = engine
        self.conversation = conversation
        self.listener = engine.listener
        _testText = testText
    }

    private var talking: Bool { conversation.active || conversation.connecting }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassPill()
            if talking {
                ConversationStatusLine(c: conversation)
                ConversationLive(c: conversation)
                ConversationLog(c: conversation).frame(maxHeight: .infinity)
                ConversationControls(c: conversation)
            } else {
                GlassFrame(label: "LENS 576×360", live: glass.isConnected) {
                    if engine.showsTitle {
                        TitleLens()
                    } else {
                        LensMirror(placeholder: "「お久しぶりです ○○さん」と話しかけると、こことグラスに相手の情報が出ます")
                    }
                }
                if let c = engine.choice { choiceCard(c).frame(maxHeight: .infinity, alignment: .top) } else { listeningCard }
                HStack(spacing: 8) {
                    Image(systemName: "text.bubble").foregroundStyle(.secondary)
                    TextField("お久しぶりです、○○さん", text: $testText)
                    Button("試す") { engine.simulate(testText) }
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Brew.caramel)
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(Color(.secondarySystemBackground), in: Capsule())
                HStack(spacing: 12) {
                    modeCard(title: listener.isRunning ? "止める" : "待ち受け",
                             subtitle: listener.isRunning ? "聞き取り中" : "名前で名刺を出す",
                             icon: listener.isRunning ? "stop.fill" : "ear",
                             tint: listener.isRunning ? .red : Brew.caramel) {
                        Task { listener.isRunning ? engine.stop() : await engine.start() }
                    }
                    modeCard(title: "会話モード", subtitle: "AI と話して操作", icon: "waveform", tint: Brew.lens) {
                        Task { await conversation.start() }
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .animation(.snappy, value: talking)
    }

    /// 聞き取りの状態と、最近聞き取った文。残りの高さいっぱいに広がり、中だけスクロールする
    private var listeningCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                LevelBars(level: listener.isRunning ? (listener.partial.isEmpty ? 0.05 : 0.3) : 0,
                          tint: listener.isRunning ? Brew.caramel : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(listener.isRunning ? (listener.partial.isEmpty ? "聞いています…" : listener.partial) : "待ち受けは止まっています")
                        .font(.callout.weight(.medium)).lineLimit(1)
                    Text(engine.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if let e = listener.error ?? conversation.error {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
            if let cap = engine.capture, let p = engine.store.person(cap.personID) {
                HStack(spacing: 8) {
                    Image(systemName: "record.circle").foregroundStyle(.red)
                    Text("\(p.displayName)さんとの会話を記録中（\(cap.lines.count)文）")
                        .font(.caption.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("保存して終える") { Task { await engine.flushCapture() } }
                        .font(.caption.weight(.semibold)).foregroundStyle(Brew.caramel)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.red.opacity(0.1), in: Capsule())
            }
            Divider().opacity(0.5)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if listener.log.isEmpty {
                            Text("聞き取った言葉がここに並びます").font(.caption).foregroundStyle(.tertiary)
                        }
                        ForEach(Array(listener.log.suffix(40).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.footnote).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear.frame(height: 1).id("logEnd")
                    }
                }
                .scrollIndicators(.visible)
                .onChange(of: listener.log.count) { _, _ in proxy.scrollTo("logEnd", anchor: .bottom) }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.08)))
    }

    /// 近い人の候補。グラスでは顔の向き、ここではタップでえらぶ
    private func choiceCard(_ c: RecallEngine.Choice) -> some View {
        let page = Array(c.people.dropFirst(c.offset).prefix(4))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("「\(c.heard)」に近い人").font(.subheadline.weight(.semibold))
                Spacer()
                if c.people.count > 4 {
                    Button("次の候補", systemImage: "arrow.down.circle") { engine.nextChoices() }
                        .font(.caption.weight(.semibold)).foregroundStyle(Brew.caramel)
                }
                Button("閉じる", systemImage: "xmark") { engine.showIdle() }
                    .labelStyle(.iconOnly).font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(Array(page.enumerated()), id: \.offset) { i, id in
                    Button { engine.pickChoice(i) } label: {
                        HStack(spacing: 8) {
                            Text(RecallEngine.choiceArrows[i]).font(.headline).foregroundStyle(Brew.lens)
                            if let p = engine.store.person(id) {
                                PersonIcon(person: p, size: 26)
                                Text(p.displayName).font(.subheadline).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            if c.mode == .first {
                Button("どれでもない: 「\(c.heard)」さんとして登録", systemImage: "person.badge.plus") {
                    engine.registerFirstMeet(c.heard)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(Brew.caramel)
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Brew.lens.opacity(0.3)))
    }

    private func modeCard(title: String, subtitle: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundStyle(tint)
                    .frame(width: 40, height: 40).background(tint.opacity(0.16), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(tint.opacity(0.35)))
        }
        .buttonStyle(.plain)
    }
}

/// 会話タブ上部の、グラスの接続状態を 1 行で出すピル
private struct GlassPill: View {
    @ObservedObject var glass = Glass.shared

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: glass.isConnected ? "eyeglasses" : "eyeglasses.slash")
                .foregroundStyle(glass.isConnected ? Brew.lens : .secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(glass.isConnected ? glass.deviceName : (glass.isPaused ? "ほかのアプリに譲っています" : "グラス未接続"))
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                if let e = glass.lastError { Text(e).font(.caption2).foregroundStyle(.red).lineLimit(1) }
                else if let g = glass.lastGesture { Text("最後の操作: \(g)").font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
            if glass.isConnected {
                Menu {
                    Button("ほかのアプリに譲る", systemImage: "arrow.left.arrow.right") { glass.pause() }
                    Button("切断", systemImage: "xmark", role: .destructive) { glass.disconnect() }
                } label: { Image(systemName: "ellipsis").font(.subheadline.weight(.bold)).frame(width: 28, height: 28) }
            } else {
                Button(glass.isPaused ? "再開" : "接続") { glass.connect() }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Brew.caramel, in: Capsule()).foregroundStyle(.white)
                    .disabled(glass.isSelecting)
            }
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(glass.isConnected ? Brew.lens.opacity(0.35) : .white.opacity(0.08)))
    }
}

private extension View {
    func embedInNavigation() -> some View { NavigationStack { self } }
}

// MARK: - 人物帳

struct PeopleListView: View {
    @EnvironmentObject var engine: RecallEngine
    @EnvironmentObject var store: PeopleStore
    @State private var editing: Person?
    @State private var importing = false
    @State private var query = ""

    var filtered: [Person] {
        query.isEmpty ? store.people : store.people.filter { p in
            p.callNames.contains { $0.localizedCaseInsensitiveContains(query) } || p.org.localizedCaseInsensitiveContains(query)
        }
    }

    private var sections: [(key: String, people: [Person])] {
        let grouped = Dictionary(grouping: filtered, by: { KanaIndex.key(for: $0) })
        return KanaIndex.keys.compactMap { key in
            guard let list = grouped[key], !list.isEmpty else { return nil }
            return (key, list.sorted { KanaIndex.sortKey($0) < KanaIndex.sortKey($1) })
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(sections, id: \.key) { section in
                        Section {
                            ForEach(section.people) { p in row(p) }
                                .onDelete { idx in
                                    let ids = idx.map { section.people[$0].id }
                                    engine.removedPeople(ids)
                                    store.people.removeAll { ids.contains($0.id) }
                                }
                        } header: {
                            Text(section.key == "A" ? "A–Z" : section.key)
                                .font(.headline).foregroundStyle(Brew.caramel)
                        }
                        .id("index-" + section.key)
                    }
                }
                .listStyle(.plain)
                .overlay(alignment: .trailing) {
                    KanaIndexBar(available: Set(sections.map(\.key))) { key in
                        proxy.scrollTo("index-" + key, anchor: .top)
                    }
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

    private func row(_ p: Person) -> some View {
        Button { engine.selectPerson(p.id); editing = p } label: {
            HStack(spacing: 12) {
                PersonIcon(person: p)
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
            .padding(.trailing, 18)
        }
        .foregroundStyle(.primary)
    }
}

/// 五十音のインデックス。読み（なければ名前の読み）の最初の文字で「あ か さ … わ」に分け、英字は A–Z、それ以外は #。
enum KanaIndex {
    static let keys = ["あ", "か", "さ", "た", "な", "は", "ま", "や", "ら", "わ", "A", "#"]
    private static let rows: [(String, String)] = [
        ("あ", "ぁあぃいぅうゔぇえぉお"), ("か", "かがきぎくぐけげこごゕゖ"), ("さ", "さざしじすずせぜそぞ"),
        ("た", "ただちぢっつづてでとど"), ("な", "なにぬねの"), ("は", "はばぱひびぴふぶぷへべぺほぼぽ"),
        ("ま", "まみむめも"), ("や", "ゃやゅゆょよ"), ("ら", "らりるれろ"), ("わ", "ゎわゐゑをん"),
    ]

    /// 並べ替えと見出しに使う読み（ひらがな）。英字の名前はそのまま小文字で返す
    static func reading(_ p: Person) -> String {
        let source = p.reading.isEmpty ? p.name : p.reading
        let trimmed = source.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.unicodeScalars.first else { return "" }
        if first.isASCII { return trimmed.lowercased() }
        if let hira = trimmed.applyingTransform(.hiraganaToKatakana, reverse: true),
           hira.unicodeScalars.allSatisfy({ (0x3041...0x309F).contains($0.value) || $0.properties.isWhitespace || $0 == "ー" }) {
            return hira
        }
        // 漢字などは読み（ローマ字）を経由してひらがなにする
        let latin = NameMatcher.latin(trimmed)
        return latin.applyingTransform(.latinToHiragana, reverse: false) ?? trimmed
    }

    static func key(for p: Person) -> String {
        let r = reading(p)
        guard let ch = r.first else { return "#" }
        if ch.isASCII { return ch.isLetter ? "A" : "#" }
        let c = String(ch)
        return rows.first { $0.1.contains(c) }?.0 ?? "#"
    }

    static func sortKey(_ p: Person) -> String { reading(p) }
}

/// 人物帳の右端に出す五十音の索引。タップ・なぞるとその行へ飛ぶ。
struct KanaIndexBar: View {
    let available: Set<String>
    let jump: (String) -> Void
    @State private var current: String?

    var body: some View {
        GeometryReader { geo in
            let keys = KanaIndex.keys
            let rowHeight = min(22, geo.size.height / CGFloat(keys.count))
            VStack(spacing: 0) {
                ForEach(keys, id: \.self) { key in
                    Text(key == "A" ? "A" : key)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(available.contains(key) ? Brew.caramel : Color.secondary.opacity(0.35))
                        .frame(width: 22, height: rowHeight)
                        .background(Circle().fill(current == key ? Brew.caramel.opacity(0.2) : .clear))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let top = (geo.size.height - rowHeight * CGFloat(keys.count)) / 2
                    let i = Int((value.location.y - top) / rowHeight)
                    guard keys.indices.contains(i) else { return }
                    // 空の行は、近い下の行（なければ上の行）へ
                    let target = keys[i...].first(where: available.contains) ?? keys[..<i].last(where: available.contains)
                    guard let target, target != current else { return }
                    current = target
                    UISelectionFeedbackGenerator().selectionChanged()
                    jump(target)
                }
                .onEnded { _ in current = nil })
            .accessibilityElement()
            .accessibilityLabel("五十音の索引")
            .accessibilityAdjustableAction { _ in }
        }
        .frame(width: 24)
        .padding(.vertical, 8)
        .padding(.trailing, 2)
    }
}

/// 人物帳の行の左に出すアイコン。X のアイコン → connpass などの写真 → 名前の頭文字の順
struct PersonIcon: View {
    let person: Person
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let data = person.xProfile?.png ?? person.photo, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Brew.caramel.opacity(0.25)
                    Text(String(person.displayName.prefix(1))).font(.headline).foregroundStyle(Brew.bean)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

struct PersonEditor: View {
    @EnvironmentObject var engine: RecallEngine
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
                    if let profile = person.xProfile, store.person(person.id)?.x == person.x {
                        Text(profile.name).font(.headline)
                        Text(profile.bio).font(.caption)
                    }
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
                        engine.selectPerson(person.id)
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

struct RecallSettingsView: View {
    @EnvironmentObject var engine: RecallEngine
    @ObservedObject var bridge = Bridge.shared

    var body: some View {
        Group {
            Form {
                Section("聞き取り") {
                    MicSourcePicker(listener: engine.listener)
                    Toggle("「はじめまして」の相手を自動で登録", isOn: $engine.autoRegisterFirstMeet)
                }
                ConversationSettingsSection(c: engine.conversation)
                NodSettingsSection(nod: engine.nod)
                BridgeSettingsSection()
                Section("合言葉") {
                    Text("お久しぶりです ○○さん / はじめまして ○○さん")
                    Text("「○○さん、お久しぶりです」のように名前が先でも反応します。").font(.caption).foregroundStyle(.secondary)
                    Text("会話モード / 会話モード終了")
                }

            }
            .navigationTitle("名刺マスター")
        }
    }
}
