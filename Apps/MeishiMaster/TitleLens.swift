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

    /// グラスに送る白黒の画像。黒地に同じ絵（グラスでは明るいところが光る）
    @MainActor
    static func glassImage(width: Int = 440, height: Int = 293) -> CGImage? {
        let view = ZStack {
            Color.black
            Image("TitleLensArt").resizable().interpolation(.high).scaledToFit()
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.cgImage
    }
}
