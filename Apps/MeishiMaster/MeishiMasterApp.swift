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
        Glass.keepsConnectionInBackground = { UserDefaults.standard.object(forKey: RecallEngine.keepInBackgroundKey) as? Bool ?? true }
        Glass.bootstrap(subscribeDeviceLogs: GlassShots.enabledAtLaunch)
        GlassShots.shared.attach(Glass.shared)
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
                PeopleListView().tabItem { Label("名刺一覧", systemImage: "person.crop.rectangle.stack") }.tag("people")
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
            // 起動時にブリッジを確かめる（Mac の名前が変わっていたら、ここでつながる URL に切り替わる）
            .task { await Bridge.shared.resolve() }
            #if DEBUG
            .task {
                // 動作確認用: 起動引数 -openTab <connect|people|settings> でそのタブを開く
                let args = ProcessInfo.processInfo.arguments
                if let i = args.firstIndex(of: "-openTab"), i + 1 < args.count {
                    try? await Task.sleep(for: .seconds(1.5))
                    navigator.tab = args[i + 1]
                }
            }
            .task {
                // 動作確認用: 起動して少ししたら会話モードを始める
                guard ProcessInfo.processInfo.arguments.contains("-startConversation") else { return }
                try? await Task.sleep(for: .seconds(4))
                await engine.conversation.start()
            }
            #endif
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
                voice.executeSpoken("名刺一覧")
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

    var body: some View {
        LiveContent(engine: engine, conversation: engine.conversation)
    }
}

private struct LiveContent: View {
    @ObservedObject var engine: RecallEngine
    @ObservedObject var conversation: ConversationMode
    @ObservedObject var listener: Listener
    @ObservedObject var glass = Glass.shared
    @State private var showOperations = false
    @State private var showTyping = false
    @State private var testText = "お久しぶりです、佐藤さん"
    /// 波形用に直近の声の大きさを貯める
    @State private var samples = Array(repeating: 0.0, count: 90)
    private let tick = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    init(engine: RecallEngine, conversation: ConversationMode) {
        self.engine = engine
        self.conversation = conversation
        self.listener = engine.listener
    }

    private var talking: Bool { conversation.active || conversation.connecting }

    var body: some View {
        // ページ全体はスクロールさせない。長いものは枠の中でスクロールする
        VStack(alignment: .leading, spacing: 14) {
            header
            if talking {
                ConversationStatusLine(c: conversation)
                ConversationLive(c: conversation)
                ConversationLog(c: conversation).frame(maxHeight: .infinity)
                ConversationControls(c: conversation)
            } else {
                GlassFrame(label: "LENS 576×360", live: glass.isConnected, crosshair: !engine.showsTitle) {
                    if engine.showsTitle { TitleLens() } else { LensRows() }
                }
                if let c = engine.choice {
                    choiceCard(c).frame(maxHeight: .infinity, alignment: .top)
                } else {
                    voiceCard
                }
                bottomButtons
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(
            LinearGradient(colors: [Color(red: 0.07, green: 0.08, blue: 0.09), .black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
        .animation(.snappy, value: talking)
        .onReceive(tick) { _ in
            let base = talking ? (conversation.muted ? 0 : conversation.level) : (listener.isRunning ? listener.level : 0)
            let v = base > 0.002 ? base * Double.random(in: 0.5...1.4) : 0
            samples.removeFirst()
            samples.append(v)
        }
        .sheet(isPresented: $showOperations) { GlassOperationsSheet() }
        .sheet(isPresented: $showTyping) { typingSheet }
    }

    // MARK: 見出し

    private var header: some View {
        HStack(spacing: 10) {
            Text("名刺マスター")
                .font(.system(size: 30, weight: .heavy))
                .lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 4)
            connectionPill
            Button("グラスでの操作", systemImage: "info.circle") { showOperations = true }
                .labelStyle(.iconOnly).font(.title2).foregroundStyle(.gray).buttonStyle(.plain)
        }
    }

    @ViewBuilder private var connectionPill: some View {
        let label = HStack(spacing: 6) {
            Circle().fill(glass.isConnected ? Brew.lens : .red).frame(width: 7, height: 7)
                .shadow(color: glass.isConnected ? Brew.lens : .clear, radius: 3)
            Image(systemName: "eyeglasses").font(.caption)
            Text(glass.isConnected ? "\(glass.deviceName) 接続中" : (glass.isPaused ? "譲っています" : "SABERA 未接続"))
                .font(.caption.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color.white.opacity(0.06), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        if glass.isConnected {
            Menu {
                Button("ほかのアプリに譲る", systemImage: "arrow.left.arrow.right") { glass.pause() }
                Button("切断", systemImage: "xmark", role: .destructive) { glass.disconnect() }
            } label: { label }
            .tint(.gray)
        } else {
            Button { glass.connect() } label: { label }
                .buttonStyle(.plain)
                .disabled(glass.isSelecting)
                .accessibilityHint("タップしてグラスにつなぐ")
        }
    }

    // MARK: 音声カード（波形・状態・聞き取った言葉）

    private var voiceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Waveform(samples: samples)
                .frame(height: 64)
            Divider().overlay(Color.white.opacity(0.08))
            HStack(spacing: 8) {
                Circle().fill(listener.isRunning ? Brew.lens : .gray).frame(width: 8, height: 8)
                    .shadow(color: listener.isRunning ? Brew.lens : .clear, radius: 3)
                Text(listener.isRunning ? "聞いています…" : "待ち受けは止まっています")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(listener.isRunning ? Brew.lens : .secondary)
                Spacer(minLength: 4)
                if let cap = engine.capture {
                    Text("会話記録中・\(cap.lines.count)文")
                        .font(.caption2.weight(.semibold)).foregroundStyle(Color(red: 1, green: 0.45, blue: 0.45))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.red.opacity(0.15), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.red.opacity(0.45)))
                    Button("保存") { Task { await engine.flushCapture() } }
                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            if let e = listener.error ?? conversation.error {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if heardLines.isEmpty {
                            Text(listener.isRunning ? "「お久しぶりです ○○さん」と話しかけてください" : engine.status)
                                .font(.callout).foregroundStyle(.tertiary)
                        }
                        ForEach(Array(heardLines.enumerated()), id: \.offset) { _, line in
                            Text("「\(line)」").font(.callout).foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                }
                .scrollIndicators(.visible)
                .onChange(of: heardLines) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.1)))
    }

    /// 最近聞き取った言葉（確定した文＋話している途中の文）
    private var heardLines: [String] {
        var lines = Array(listener.log.suffix(30))
        if !listener.partial.isEmpty { lines.append(listener.partial) }
        return lines
    }

    // MARK: 下のボタン

    private var bottomButtons: some View {
        HStack(spacing: 10) {
            pillButton(title: listener.isRunning ? "待ち受け中" : "待ち受け", subtitle: "名前で名刺を表示",
                       icon: "ear", tint: Brew.caramel, active: listener.isRunning) {
                Task { listener.isRunning ? engine.stop() : await engine.start() }
            }
            pillButton(title: "AI会話", subtitle: "声で操作・検索", icon: "waveform", tint: Brew.lens, active: false) {
                Task { await conversation.start() }
            }
            Button { showTyping = true } label: {
                Image(systemName: "keyboard").font(.title3).foregroundStyle(.gray)
                    .frame(width: 54, height: 54)
                    .background(Color.white.opacity(0.06), in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("文字で試す")
        }
    }

    private func pillButton(title: String, subtitle: String, icon: String, tint: Color, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 22, weight: .semibold)).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.subheadline.weight(.bold)).foregroundStyle(.primary)
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                }
                .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).frame(height: 58)
            .background(tint.opacity(active ? 0.22 : 0.08), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(active ? 1 : 0.75), lineWidth: active ? 2 : 1.5))
            .shadow(color: tint.opacity(active ? 0.5 : 0.25), radius: active ? 12 : 6)
        }
        .buttonStyle(.plain)
    }

    private var typingSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("文字で試す").font(.headline)
            HStack {
                TextField("お久しぶりです、○○さん", text: $testText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { engine.simulate(testText); showTyping = false }
                Button("試す") { engine.simulate(testText); showTyping = false }
                    .buttonStyle(.borderedProminent).tint(Brew.caramel)
            }
        }
        .padding(20)
        .presentationDetents([.height(150)])
    }

    // MARK: 近い人の候補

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
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
        .padding(16)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Brew.lens.opacity(0.3)))
    }
}

/// グラスに出ている行を、名刺らしく見せる（1 行目は名前として大きく、2 行目は所属）
private struct LensRows: View {
    @ObservedObject var glass = Glass.shared

    var body: some View {
        let rows = glass.mirror
        VStack(alignment: .leading, spacing: 4) {
            if rows.isEmpty {
                Text("「お久しぶりです ○○さん」と話しかけると、こことグラスに相手の情報が出ます")
                    .font(.callout).foregroundStyle(.gray)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                Text(row.isEmpty ? " " : row)
                    .font(index == 0 ? .system(size: 22, weight: .bold, design: .rounded)
                          : .system(size: index == 1 ? 14 : 14, weight: .medium, design: .rounded))
                    .foregroundStyle(index == 1 ? Brew.lens.opacity(0.75) : Brew.lens)
                    .shadow(color: Brew.lens.opacity(index == 0 ? 0.5 : 0.25), radius: 4)
                    .lineLimit(1)
                    .padding(.bottom, index == 1 ? 6 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            if let portrait = glass.portrait {
                Image(portrait, scale: 1, label: Text("プロフィール画像"))
                    .resizable().interpolation(.none).scaledToFit()
                    .colorMultiply(Brew.lens)
                    .frame(width: 46, height: 46)
                    .padding(4)
                    .background(Brew.lens.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Brew.lens.opacity(0.5)))
            }
        }
    }
}

/// 声の大きさの波形。真ん中の線から上下に伸びる棒。左が古く右が新しい
struct Waveform: View {
    var samples: [Double]

    var body: some View {
        Canvas { ctx, size in
            let mid = size.height / 2
            let step = size.width / CGFloat(max(1, samples.count - 1))
            let shading = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [Brew.lens.opacity(0.6), Brew.lens, Brew.caramel, Brew.caramel.opacity(0.6)]),
                startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
            var base = Path()
            base.move(to: CGPoint(x: 0, y: mid))
            base.addLine(to: CGPoint(x: size.width, y: mid))
            ctx.stroke(base, with: shading, lineWidth: 1.2)
            var bars = Path()
            for (i, v) in samples.enumerated() {
                let a = CGFloat(min(1, v * 7)) * mid * 0.95
                guard a > 0.5 else { continue }
                let x = CGFloat(i) * step
                bars.move(to: CGPoint(x: x, y: mid - a))
                bars.addLine(to: CGPoint(x: x, y: mid + a))
            }
            ctx.addFilter(.shadow(color: Brew.lens.opacity(0.6), radius: 4))
            ctx.stroke(bars, with: shading, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 名刺一覧

struct PeopleListView: View {
    @EnvironmentObject var engine: RecallEngine
    @EnvironmentObject var store: PeopleStore
    @State private var editing: Person?
    @State private var importing = false
    @State private var query = ""
    /// 目のマークに斜線（true）のときは、決まった人だけを表示する
    @AppStorage(PeopleStore.limitedKey) private var limited = false

    private var visiblePeople: [Person] {
        limited ? store.people.filter(store.isAlwaysShown) : store.people
    }

    var filtered: [Person] {
        query.isEmpty ? visiblePeople : visiblePeople.filter { p in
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
            .navigationTitle("名刺一覧 \(visiblePeople.count)人")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(limited ? "全員を表示する" : "選んだ人だけ表示する",
                           systemImage: limited ? "eye.slash" : "eye") { limited.toggle() }
                }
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

/// 名刺一覧の右端に出す五十音の索引。タップ・なぞるとその行へ飛ぶ。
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

/// 名刺一覧の行の左に出すアイコン。X のアイコン → connpass などの写真 → 名前の頭文字の順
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
                    Toggle("目のマークが斜線でも表示する", isOn: Binding(
                        get: { store.isAlwaysShown(person) },
                        set: { store.setAlwaysShown(person, $0) }))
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

/// 名刺の文字、イベントの参加者メモ、SNS のプロフィールなどを貼ると、Claude が名刺一覧の形にする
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
    @AppStorage(RecallEngine.keepInBackgroundKey) private var keepInBackground = true
    @ObservedObject var bridge = Bridge.shared

    var body: some View {
        Group {
            Form {
                Section {
                    MicSourcePicker(listener: engine.listener)
                    Toggle("「はじめまして」の相手を自動で登録", isOn: $engine.autoRegisterFirstMeet)
                    Toggle("スマホを閉じても動かす", isOn: $keepInBackground)
                } header: {
                    Text("聞き取り")
                } footer: {
                    Text("オンのときは、画面を消したり別のアプリに移ったりしても、グラスとつないだまま待ち受け・会話モード・グラスの撮影を続けます（電池は早く減ります）。グラスを使う別の SABERA アプリに切り替えるときはオフにしてください。")
                }
                ConversationSettingsSection(c: engine.conversation)
                NodSettingsSection(nod: engine.nod)
                GlassShotsSection()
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
