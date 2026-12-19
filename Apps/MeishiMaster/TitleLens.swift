import SwiftUI

/// 待ち受けも会話モードもしていないときのタイトル。いただいた絵（Assets の TitleLensArt）をそのまま使う
struct TitleLens: View {
    var body: some View {
        Image("TitleLensArt")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .shadow(color: Brew.lens.opacity(0.25), radius: 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("名刺マスター")
    }

    /// グラスに送る画像。黒地に同じ絵を、グラス向けに線画へ単純化する。
    /// グラスへの画像は数百バイトずつ送られるので、元の絵（暗い灰色の縁・グラデーション・走査線）のままだと
    /// 届くまで 10 秒以上かかり、途中で別の送信が入ると消えてしまう。
    /// 暗いところは真っ黒、明るいところは 2 段階にまとめて、圧縮が効く（送る量が半分ほどになる）形にする
    @MainActor
    static func glassImage(width: Int = 400, height: Int = 226) -> CGImage? {
        let view = ZStack {
            Color.black
            Image("TitleLensArt").resizable().interpolation(.high).scaledToFit()
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        guard let rendered = renderer.cgImage else { return nil }
        return posterized(rendered)
    }

    /// 明るさ 80 未満は黒、170 未満は中間、それ以上は最大の 3 段階にする
    static func posterized(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h)
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        for i in bytes.indices {
            let v = bytes[i]
            bytes[i] = v < 80 ? 0 : (v < 170 ? 150 : 255)
        }
        // 画素はコピーして画像に持たせる（作業用の配列が消えても絵が壊れないように）
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
