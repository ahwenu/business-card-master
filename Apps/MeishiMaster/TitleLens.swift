import SwiftUI

/// 正面から見た右側のレンズの形（鼻側が左、外側が右）。
/// 上辺はほぼ水平で外側へ少し上がり、外側はまっすぐ下りて丸く、鼻側は下へ向かって内に入る。
/// mirrored: 左右反転（反対側のレンズ用）
struct LensShape: Shape {
    var mirrored = false

    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        func p(_ fx: CGFloat, _ fy: CGFloat) -> CGPoint {
            CGPoint(x: r.minX + w * (mirrored ? 1 - fx : fx), y: r.minY + h * fy)
        }
        var path = Path()
        path.move(to: p(0.07, 0.09))
        path.addCurve(to: p(0.82, 0.01), control1: p(0.30, 0.02), control2: p(0.60, 0.0))
        path.addQuadCurve(to: p(1.0, 0.15), control: p(0.99, 0.0))
        path.addCurve(to: p(0.72, 1.0), control1: p(1.0, 0.60), control2: p(0.97, 1.0))
        path.addLine(to: p(0.30, 1.0))
        path.addCurve(to: p(0.0, 0.58), control1: p(0.10, 1.0), control2: p(0.01, 0.84))
        path.addCurve(to: p(0.07, 0.09), control1: p(-0.01, 0.34), control2: p(0.0, 0.14))
        path.closeSubpath()
        return path
    }
}

/// 参考画像の構図：半透明のフレーム（左レンズは端が切れる・ブリッジ・外側の飾り）と、
/// 緑に光る右レンズ。レンズの中に「LIVE LENS」の札と、四隅に括弧のついた窓。窓に「名刺マスター」。
/// mono: グラスに送る白黒版（黒地に白）
struct GlassesMark: View {
    var mono = false

    private var accent: Color { mono ? .white : Brew.lens }
    private var frameColor: Color { .white.opacity(mono ? 0.32 : 0.13) }
    private var frameLine: Color { .white.opacity(mono ? 0.55 : 0.28) }

    var body: some View {
        GeometryReader { geo in
            let W = geo.size.width, H = geo.size.height
            // 右レンズ（主役）
            let lens = CGRect(x: W * 0.36, y: H * 0.12, width: W * 0.52, height: H * 0.80)
            // 左レンズ（端が切れて見える）
            let left = CGRect(x: -W * 0.30, y: H * 0.12, width: W * 0.52, height: H * 0.80)
            let band = W * 0.045
            ZStack {
                // フレーム：左レンズの縁・ブリッジ・右レンズの縁・外側の飾り
                // 左レンズとブリッジは、左へ行くほど薄く消える
                ZStack {
                    LensShape(mirrored: true).path(in: left)
                        .stroke(frameColor, lineWidth: band)
                    LensShape(mirrored: true).path(in: left.insetBy(dx: -band / 2, dy: -band / 2))
                        .stroke(frameLine, lineWidth: 1)
                }
                .mask(LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: UnitPoint(x: 0.3, y: 0.5)))
                Group {
                    Path { p in
                        p.move(to: CGPoint(x: left.maxX - band * 0.2, y: lens.minY + band * 0.6))
                        p.addQuadCurve(to: CGPoint(x: lens.minX + band * 0.2, y: lens.minY + band * 0.6),
                                       control: CGPoint(x: (left.maxX + lens.minX) / 2, y: lens.minY - band * 0.4))
                    }
                    .stroke(frameColor, style: StrokeStyle(lineWidth: band * 1.3, lineCap: .round))
                    LensShape().path(in: lens)
                        .stroke(frameColor, lineWidth: band)
                    // 外側の飾り（ヨロイ）とカプセル形の鋲
                    RoundedRectangle(cornerRadius: band * 0.5)
                        .fill(frameColor)
                        .frame(width: W * 0.08, height: H * 0.17)
                        .position(x: lens.maxX + W * 0.025, y: lens.minY + H * 0.12)
                    Capsule().fill(.white.opacity(mono ? 0.8 : 0.35))
                        .frame(width: W * 0.04, height: H * 0.035)
                        .position(x: lens.maxX + W * 0.035, y: lens.minY + H * 0.11)
                }
                // フレームの縁の細い線
                LensShape().path(in: lens.insetBy(dx: -band / 2, dy: -band / 2))
                    .stroke(frameLine, lineWidth: 1)

                // 右レンズの中：うっすら緑・走査線・光る内側の線
                let inner = lens.insetBy(dx: band * 0.75, dy: band * 0.75)
                LensShape().path(in: inner)
                    .fill(RadialGradient(colors: [accent.opacity(mono ? 0 : 0.14), accent.opacity(mono ? 0 : 0.03)],
                                         center: .center, startRadius: 0, endRadius: inner.width * 0.6))
                if !mono {
                    Canvas { ctx, size in
                        var lines = Path()
                        var y = inner.minY
                        while y < inner.maxY { lines.move(to: CGPoint(x: inner.minX, y: y)); lines.addLine(to: CGPoint(x: inner.maxX, y: y)); y += 3 }
                        ctx.clip(to: LensShape().path(in: inner))
                        ctx.stroke(lines, with: .color(accent.opacity(0.05)), lineWidth: 1)
                    }
                }
                LensShape().path(in: inner)
                    .stroke(accent, lineWidth: max(2, W * 0.006))
                    .shadow(color: accent.opacity(mono ? 0 : 0.8), radius: 6)

                // LIVE LENS の札（右上）
                Text("LIVE LENS")
                    .font(.system(size: max(8, W * 0.026), weight: .semibold, design: .rounded))
                    .foregroundStyle(accent)
                    .padding(.horizontal, W * 0.012).padding(.vertical, W * 0.006)
                    .background(accent.opacity(mono ? 0 : 0.1), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(accent.opacity(0.7), lineWidth: 1))
                    .position(x: inner.maxX - W * 0.11, y: inner.minY + H * 0.115)

                // 括弧つきの窓に「名刺マスター」
                let card = CGRect(x: inner.minX + inner.width * 0.08, y: inner.minY + inner.height * 0.32,
                                  width: inner.width * 0.84, height: inner.height * 0.36)
                ZStack {
                    RoundedRectangle(cornerRadius: W * 0.015)
                        .fill(accent.opacity(mono ? 0 : 0.08))
                    RoundedRectangle(cornerRadius: W * 0.015)
                        .stroke(accent.opacity(0.5), lineWidth: 1)
                    CornerBrackets(length: card.width * 0.08)
                        .stroke(accent, style: StrokeStyle(lineWidth: max(2, W * 0.006), lineCap: .round))
                        .shadow(color: accent.opacity(mono ? 0 : 0.7), radius: 4)
                    HStack(spacing: card.width * 0.04) {
                        Circle().fill(accent).frame(width: card.height * 0.16, height: card.height * 0.16)
                            .shadow(color: accent.opacity(mono ? 0 : 0.8), radius: 4)
                        Text("名刺マスター")
                            .font(.system(size: card.height * 0.46, weight: .heavy, design: .rounded))
                            .foregroundStyle(mono ? Color.white : Color.white.opacity(0.92))
                            .lineLimit(1).minimumScaleFactor(0.4)
                    }
                    .padding(.horizontal, card.width * 0.07)
                }
                .frame(width: card.width, height: card.height)
                .position(x: card.midX, y: card.midY)
            }
            .frame(width: W, height: H)
            .clipped()
        }
        .aspectRatio(1000.0 / 620.0, contentMode: .fit)
    }
}

/// 四隅の括弧（角だけの線）
struct CornerBrackets: Shape {
    var length: CGFloat

    func path(in r: CGRect) -> Path {
        var p = Path()
        let l = min(length, r.width / 3, r.height / 3)
        for (x, y, dx, dy) in [(r.minX, r.minY, 1.0, 1.0), (r.maxX, r.minY, -1.0, 1.0),
                               (r.minX, r.maxY, 1.0, -1.0), (r.maxX, r.maxY, -1.0, -1.0)] {
            p.move(to: CGPoint(x: x, y: y + dy * l))
            p.addLine(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x + dx * l, y: y))
        }
        return p
    }
}

/// 待ち受けも会話モードもしていないときのタイトル
struct TitleLens: View {
    var body: some View {
        GlassesMark()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("名刺マスター")
    }

    /// グラスに送る白黒の画像。黒地に白（グラスでは白が光る）
    @MainActor
    static func glassImage(width: Int = 440, height: Int = 273) -> CGImage? {
        let view = ZStack {
            Color.black
            GlassesMark(mono: true)
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.cgImage
    }
}
