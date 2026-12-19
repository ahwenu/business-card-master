import SwiftUI

/// 喫茶店トーンの配色（AHWENU'S COFFEE）
enum Brew {
    static let bean = Color(red: 0.24, green: 0.15, blue: 0.10)
    static let crema = Color(red: 0.96, green: 0.92, blue: 0.85)
    static let caramel = Color(red: 0.80, green: 0.52, blue: 0.25)
    static let lens = Color(red: 0.35, green: 1.0, blue: 0.55)
}

/// グラスの接続状態と操作
struct GlassStatusCard: View {
    @ObservedObject var glass = Glass.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: glass.isConnected ? "eyeglasses" : "eyeglasses.slash")
                    .font(.title2)
                    .foregroundStyle(glass.isConnected ? Brew.caramel : .secondary)
                VStack(alignment: .leading) {
                    Text(glass.isConnected ? glass.deviceName : (glass.isPaused ? "ほかのアプリに譲っています" : "グラス未接続"))
                        .font(.headline)
                    if let g = glass.lastGesture {
                        Text("最後の操作: \(g)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if glass.isConnected {
                    Menu {
                        Button("ほかのアプリに譲る", systemImage: "arrow.left.arrow.right") { glass.pause() }
                        Button("切断", systemImage: "xmark", role: .destructive) { glass.disconnect() }
                    } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                } else {
                    Button(glass.isPaused ? "再開" : "接続") { glass.connect() }
                        .buttonStyle(.borderedProminent).tint(Brew.caramel)
                        .disabled(glass.isSelecting)
                }
            }
            if let e = glass.lastError {
                Text(e).font(.caption).foregroundStyle(.red)
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemBackground)))
    }
}

/// グラスに出している内容を iPhone にも映す（発表時に画面ミラーリングで見せられる）
struct LensMirror: View {
    @ObservedObject var glass = Glass.shared
    var placeholder = "グラスの表示がここに映ります"

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 14).fill(.black)
            if let img = glass.mirrorImage {
                Image(decorative: img, scale: 1).resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                    .colorMultiply(Brew.lens).padding(8)
            }
            VStack(alignment: .leading, spacing: 2) {
                if glass.mirror.isEmpty && glass.mirrorImage == nil {
                    Text(placeholder).foregroundStyle(.gray)
                }
                ForEach(Array(glass.mirror.enumerated()), id: \.offset) { index, row in
                    Text(row.isEmpty ? " " : row)
                        .font(.system(size: 15, weight: .medium, design: .rounded))
                        .foregroundStyle(Brew.lens)
                        .lineLimit(1)
                        .padding(.trailing, glass.hasPortrait(at: index) ? 48 : 0)
                }
            }
            .padding(12)
        }
        .aspectRatio(576.0 / 360.0, contentMode: .fit)
        .overlay(alignment: .topTrailing) {
            if let portrait = glass.portrait {
                Image(portrait, scale: 1, label: Text("Xのプロフィール画像"))
                    .resizable().scaledToFit().frame(width: 40, height: 40).padding(10)
                    .offset(y: CGFloat(glass.portraitRow) * 20)
            }
        }
        .accessibilityLabel("グラスの表示")
    }
}

/// ブリッジ（Mac の Claude）の設定
struct BridgeSettingsSection: View {
    @ObservedObject var bridge = Bridge.shared

    var body: some View {
        Section {
            TextField("http://Mac名.local:8787", text: $bridge.baseURL)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            SecureField("トークン", text: $bridge.token)
            HStack {
                Button("接続を確かめる") { Task { await bridge.ping() } }
                Spacer()
                switch bridge.reachable {
                case .some(true): Label("つながりました", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .some(false): Label("つながりません", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                case .none: EmptyView()
                }
            }
        } header: {
            Text("Claude ブリッジ（Mac）")
        } footer: {
            Text("Mac で bridge/start.sh を動かすと、Mac の Claude Code が答えを作ります。会場の Wi-Fi で端末同士がつながらないときは、iPhone のインターネット共有に Mac をつないでください。")
        }
    }
}

struct MicSourcePicker: View {
    @ObservedObject var listener: Listener
    var body: some View {
        Picker("マイク", selection: $listener.source) {
            ForEach(Listener.Source.allCases) { Text($0.rawValue).tag($0) }
        }
    }
}

/// 聞き取り中の文字を出す小さな帯
struct ListeningBar: View {
    @ObservedObject var listener: Listener
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(listener.isRunning ? .red : .gray).frame(width: 10, height: 10)
            Text(listener.isRunning ? (listener.partial.isEmpty ? "聞いています…" : listener.partial) : "停止中")
                .font(.callout).lineLimit(2).foregroundStyle(listener.partial.isEmpty ? .secondary : .primary)
            Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.tertiarySystemBackground)))
    }
}

/// 日本語の名前どうしを、読み（ローマ字）に直して比べる
enum NameMatcher {
    /// 漢字・かなをローマ字に（漢字は辞書の読み。人名は外れることがあるので読みも併用する）
    static func latin(_ text: String) -> String {
        let s = text as NSString
        let tokenizer = CFStringTokenizerCreate(nil, s, CFRange(location: 0, length: s.length), kCFStringTokenizerUnitWordBoundary, Locale(identifier: "ja") as CFLocale)
        var out = ""
        var type = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while type != [] {
            if let lat = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String {
                out += lat
            } else {
                let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                out += s.substring(with: NSRange(location: r.location, length: r.length))
            }
            type = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        let m = NSMutableString(string: out)
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripCombiningMarks, false)
        return (m as String).lowercased().filter { $0.isLetter }
            .replacingOccurrences(of: "ou", with: "o").replacingOccurrences(of: "uu", with: "u")
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    /// 0（違う）〜 1（同じ）
    static func similarity(_ a: String, _ b: String) -> Double {
        let la = latin(a), lb = latin(b)
        guard !la.isEmpty, !lb.isEmpty else { return 0 }
        if la == lb { return 1 }
        if la.hasPrefix(lb) || lb.hasPrefix(la) { return 0.85 * Double(min(la.count, lb.count)) / Double(max(la.count, lb.count)) + 0.15 }
        let d = distance(la, lb)
        return max(0, 1 - Double(d) / Double(max(la.count, lb.count)))
    }
}
