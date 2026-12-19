import SwiftUI
import UIKit
import SaberaAppSDK

/// グラスの画面が変わるたびに、SDK の captureScreenshot で 1 枚撮って保存する。
/// ・書き換えが続く間は待ち、落ち着いてから撮る（点灯中の静止画面で撮る必要があるため）
/// ・同時に 2 枚は撮れないので、撮影中に変わったら撮り終えてからもう 1 枚
/// ・前と同じ画面なら保存しない
/// ・開発用ファームウェアのグラスでしか撮れない。撮れないと分かったら、つなぎ直すまで試さない
@MainActor
final class GlassShots: ObservableObject {
    static let shared = GlassShots()

    static let enabledKey = "meishi.glassShots.enabled"
    /// 起動時の設定（ログ購読は接続前に決める必要があるため）
    static var enabledAtLaunch: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    static let width = 640, height = 480
    /// これより古いものは消す
    static let keep = 300
    /// 書き換えが止まってから撮るまでの待ち時間
    static let settle: Duration = .milliseconds(1200)
    /// 画像を送ったときの待ち時間。転送中に撮ると転送が途切れて画像が出なくなるため、届き終わるまで待つ
    static let settleImage: Duration = .seconds(25)
    /// 画像は届くまで数秒かかるので、撮ったあと少ししてもう 1 枚確かめる（同じ画面なら保存しない）
    static let followUp: Duration = .seconds(5)

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            #if DEBUG
            GlassesSDK.shared.setSubscribeDeviceLogOnConnect(enabled: enabled)
            #endif
            if enabled { unsupported = false; status = "グラスをつなぎ直すと撮り始めます" } else { pending?.cancel(); status = "撮っていません" }
        }
    }
    @Published private(set) var status = "画面が変わるのを待っています"
    @Published private(set) var files: [URL] = []
    @Published private(set) var capturing = false
    /// 撮れないグラス・つなぎ方だと分かった（つなぎ直すとまた試す）
    @Published private(set) var unsupported = false

    let folder: URL
    private weak var glass: Glass?
    private var pending: Task<Void, Never>?
    private var again = false
    private var lastDigest: Int?
    private var timeouts = 0
    private var wasConnected = false

    private init() {
        enabled = Self.enabledAtLaunch
        folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GlassShots", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
        if !enabled { status = "撮っていません" }
        #if !DEBUG
        status = "開発用ビルドでだけ撮れます"
        #endif
    }

    func attach(_ glass: Glass) {
        self.glass = glass
        glass.onScreenChanged = { [weak self] withImage in self?.screenChanged(withImage: withImage) }
        if Self.singleShotOnly {
            Task { [weak self, weak glass] in
                if ProcessInfo.processInfo.arguments.contains("-testImage") {
                    // 動作確認用: 30 秒後に 64×64 の白い四角を置いてみる
                    try? await Task.sleep(for: .seconds(30))
                    if let title = TitleLens.glassImage() {
                        glass?.commandManager?.sendCanvasImage(id: 0, x: Int32((576 - title.width) / 2), y: Int32((360 - title.height) / 2),
                                                               width: Int32(title.width), height: Int32(title.height), grayscale: Pixels.gray(title))
                    }
                    try? await Task.sleep(for: .seconds(30))
                } else {
                    try? await Task.sleep(for: .seconds(60))
                }
                await self?.capture()
            }
        }
    }

    /// 画面が書き換わった。しばらく書き換えが止まったら撮る
    private var imagePending = false

    /// 動作確認用: 起動引数 -singleGlassShot のときは、画面が変わっても撮らず、起動 60 秒後に 1 枚だけ撮る
    static let singleShotOnly = ProcessInfo.processInfo.arguments.contains("-singleGlassShot")

    func screenChanged(withImage: Bool = false) {
        guard enabled, !Self.singleShotOnly, let glass else { return }
        if glass.isConnected != wasConnected {
            wasConnected = glass.isConnected
            // つなぎ直したら、撮れるかどうかをもう一度試す
            if glass.isConnected { unsupported = false; timeouts = 0 }
        }
        guard glass.isConnected, !unsupported else { return }
        // 画像の転送が終わるまでは、あとから来た文字だけの変更でも長く待つ
        if withImage { imagePending = true }
        if capturing { again = true; return }
        pending?.cancel()
        let wait = imagePending ? Self.settleImage : Self.settle
        pending = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.imagePending = false
            await self?.capture()
            // 画面が変わらないままなら、もう 1 枚（画像の転送が遅れて写っていなかったとき用）
            // 画像のときは遅れて届くことがあるので、少し長めにおいてからもう 1 枚
            try? await Task.sleep(for: wait == Self.settleImage ? .seconds(35) : Self.followUp)
            guard !Task.isCancelled else { return }
            await self?.capture()
        }
    }

    /// 今の画面を 1 枚撮る（設定画面の「今すぐ撮る」からも呼ぶ）
    func capture() async {
        guard let glass, glass.isConnected, !capturing else { return }
        capturing = true
        status = "撮っています…"
        do {
            if let pixels = try await glass.captureScreenshot() {
                timeouts = 0
                let digest = pixels.hashValue
                if digest == lastDigest {
                    status = "前と同じ画面なので保存しませんでした"
                } else if let url = save(pixels) {
                    lastDigest = digest
                    status = "撮りました \(Self.timeFormatter.string(from: Date()))"
                    files.insert(url, at: 0)
                    trim()
                }
            } else {
                status = "表示が落ち着かず撮れませんでした"
            }
        } catch {
            status = explain(error)
        }
        capturing = false
        if again {
            again = false
            screenChanged(withImage: imagePending)
        }
    }

    private func explain(_ error: Error) -> String {
        let kotlin = (error as NSError).userInfo["KotlinException"]
        if kotlin is GlassScreenshotTimeoutException {
            timeouts += 1
            if timeouts >= 2 {
                unsupported = true
                return "グラスが画面を返しません。画面取得に対応した開発用ファームウェアが必要です"
            }
            return "時間内に画面が届きませんでした"
        }
        if kotlin is KotlinIllegalStateException {
            unsupported = true
            return "グラスをつなぎ直すと撮れるようになります（ログの購読が必要です）"
        }
        return "撮れませんでした: \(error.localizedDescription)"
    }

    // MARK: 保存

    /// 緑の明るさをそのまま、グラスで見える色（黒地に緑）の PNG にする
    private func save(_ pixels: Data) -> URL? {
        let w = Self.width, h = Self.height
        guard pixels.count >= w * h else { status = "画面のデータが足りません（\(pixels.count) バイト）"; return nil }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        pixels.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            for i in 0..<(w * h) {
                let v = src[i]
                rgba[i * 4] = UInt8(Double(v) * 0.30)
                rgba[i * 4 + 1] = v
                rgba[i * 4 + 2] = UInt8(Double(v) * 0.55)
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let png = UIImage(cgImage: image).pngData() else { status = "画像にできませんでした"; return nil }
        let url = folder.appendingPathComponent("glass-\(Self.fileFormatter.string(from: Date())).png")
        do { try png.write(to: url) } catch { status = "保存できませんでした: \(error.localizedDescription)"; return nil }
        return url
    }

    private func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        files = urls.filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// 古いものから消して keep 枚に収める
    private func trim() {
        guard files.count > Self.keep else { return }
        for url in files[Self.keep...] { try? FileManager.default.removeItem(at: url) }
        files = Array(files.prefix(Self.keep))
    }

    func removeAll() {
        for url in files { try? FileManager.default.removeItem(at: url) }
        files = []
        lastDigest = nil
    }

    private static let fileFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f
    }()
    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

// MARK: - 設定画面

struct GlassShotsSection: View {
    @ObservedObject var shots = GlassShots.shared
    @ObservedObject var glass = Glass.shared

    var body: some View {
        Section {
            Toggle("画面が変わるたびに撮る", isOn: $shots.enabled)
            HStack {
                Text(shots.status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if shots.capturing { ProgressView() }
            }
            if let latest = shots.files.first, let image = UIImage(contentsOfFile: latest.path) {
                Image(uiImage: image)
                    .resizable().interpolation(.none).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("最後に撮ったグラスの画面")
            }
            Button("今すぐ撮る", systemImage: "camera") { Task { await shots.capture() } }
                .disabled(!glass.isConnected || shots.capturing)
            NavigationLink {
                GlassShotsGallery()
            } label: {
                Label("撮った画面（\(shots.files.count)枚）", systemImage: "photo.on.rectangle")
            }
            .disabled(shots.files.isEmpty)
        } header: {
            Text("グラスのスクリーンショット")
        } footer: {
            Text("グラスに出る画面が変わるたびに、少し待って 1 枚撮ります。画面取得に対応した開発用ファームウェアのグラスでだけ撮れます。オンの間はグラスが深いスリープに入らないため、電池が早く減ります。切り替えはグラスをつなぎ直したあとに効きます。新しい \(GlassShots.keep) 枚まで残します。")
        }
    }
}

struct GlassShotsGallery: View {
    @ObservedObject var shots = GlassShots.shared
    @State private var confirmDelete = false

    var body: some View {
        List {
            ForEach(shots.files, id: \.self) { url in
                VStack(alignment: .leading, spacing: 6) {
                    if let image = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    HStack {
                        Text(Self.label(url)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                    }
                }
            }
        }
        .navigationTitle("撮った画面")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("すべて消す", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    .disabled(shots.files.isEmpty)
            }
        }
        .confirmationDialog("撮った画面 \(shots.files.count) 枚をすべて消しますか？ 元に戻せません。",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("すべて消す", role: .destructive) { shots.removeAll() }
        }
    }

    /// glass-20261219-131500-123.png → 12/19 13:15:00
    static func label(_ url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        let parts = name.split(separator: "-")
        guard parts.count >= 3, parts[1].count == 8, parts[2].count == 6 else { return name }
        let d = parts[1], t = parts[2]
        func s(_ x: Substring, _ a: Int, _ b: Int) -> Substring { x.dropFirst(a).prefix(b - a) }
        return "\(s(d, 4, 6))/\(s(d, 6, 8)) \(s(t, 0, 2)):\(s(t, 2, 4)):\(s(t, 4, 6))"
    }
}
