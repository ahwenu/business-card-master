import SwiftUI

/// ウェリントン型のレンズの形。上辺はゆるいアーチ、外側は下に向かって内へ傾き、底は広く丸い。
/// noseOnRight: 鼻側（ブリッジ側）が右か。左レンズは true、右レンズは false。
struct LensShape: Shape {
    var noseOnRight = true

    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        // 左レンズの形で描いて、右レンズは左右反転する
        func p(_ fx: CGFloat, _ fy: CGFloat) -> CGPoint {
            CGPoint(x: r.minX + w * (noseOnRight ? fx : 1 - fx), y: r.minY + h * fy)
        }
        var path = Path()
        path.move(to: p(0.02, 0.16))
        path.addCurve(to: p(0.60, 0.0), control1: p(0.14, 0.02), control2: p(0.40, -0.01))
        path.addCurve(to: p(1.0, 0.20), control1: p(0.82, 0.01), control2: p(0.98, 0.05))
        path.addCurve(to: p(0.84, 1.0), control1: p(1.02, 0.56), control2: p(1.0, 0.98))
        path.addLine(to: p(0.30, 1.0))
        path.addCurve(to: p(0.02, 0.16), control1: p(0.15, 1.0), control2: p(0.09, 0.70))
        path.closeSubpath()
        return path
    }
}

/// レンズの外側上の飾り（ヨロイ）。四角いかたまりが外へ少し張り出す。
struct EndPieceShape: Shape {
    var onLeft = true

    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        func p(_ fx: CGFloat, _ fy: CGFloat) -> CGPoint {
            CGPoint(x: r.minX + w * (onLeft ? fx : 1 - fx), y: r.minY + h * fy)
        }
        var path = Path()
        path.move(to: p(0.10, 0.04))
        path.addLine(to: p(1.0, 0.0))
        path.addLine(to: p(1.0, 1.0))
        path.addQuadCurve(to: p(0.22, 0.70), control: p(0.40, 0.98))
        path.addQuadCurve(to: p(0.0, 0.24), control: p(0.02, 0.62))
        path.addQuadCurve(to: p(0.10, 0.04), control: p(-0.01, 0.06))
        path.closeSubpath()
        return path
    }
}

/// 太いセルフレームの右レンズ 1 枚（外側上に飾り鋲）。レンズの中に「名刺マスター」。
/// 全体の縦横比は 1000:740。
struct GlassesMark<Frame: ShapeStyle, Ink: ShapeStyle>: View {
    var frame: Frame
    var ink: Ink
    /// 飾り鋲の色（フレームの上に打つ点）
    var rivet: Color = .black
    var rimScale: CGFloat = 1
    var glow: Color = .clear

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 1000
            let lens = CGSize(width: 840 * s, height: 640 * s)
            let lensX = 40 * s, top = 60 * s
            let rim = 52 * s * rimScale
            ZStack(alignment: .topLeading) {
                // 外側上の飾り（ヨロイ）と飾り鋲（右レンズなので右側）
                let endX = lensX + lens.width - 40 * s
                EndPieceShape(onLeft: false)
                    .fill(frame)
                    .frame(width: 150 * s, height: 190 * s)
                    .offset(x: endX, y: top + 24 * s)
                ForEach([0.0, 1.0], id: \.self) { i in
                    Circle().fill(rivet)
                        .frame(width: 26 * s, height: 26 * s)
                        .position(x: endX + (98 - i * 44) * s, y: top + 94 * s)
                }

                // レンズの縁（太いセルフレーム）
                LensShape(noseOnRight: false)
                    .stroke(frame, style: StrokeStyle(lineWidth: rim, lineJoin: .round))
                    .frame(width: lens.width, height: lens.height)
                    .offset(x: lensX, y: top)

                // 文字（レンズの中に 1 行で）
                Text("名刺マスター")
                    .font(.system(size: 124 * s, weight: .heavy, design: .rounded))
                    .foregroundStyle(ink)
                    .lineLimit(1).minimumScaleFactor(0.4)
                    .frame(width: lens.width * 0.78, height: lens.height * 0.8)
                    .offset(x: lensX + lens.width * 0.11, y: top + lens.height * 0.06)
            }
            .shadow(color: glow, radius: 60 * s)
        }
        .aspectRatio(1000.0 / 740.0, contentMode: .fit)
    }
}

/// 待ち受けも会話モードもしていないときのタイトル
struct TitleLens: View {
    var body: some View {
        VStack(spacing: 10) {
            GlassesMark(
                frame: LinearGradient(colors: [Brew.lens, Brew.lens.opacity(0.75), Brew.caramel.opacity(0.9)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing),
                ink: Brew.lens,
                rivet: .black,
                glow: Brew.lens.opacity(0.4))
            Text("MEISHI MASTER")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .tracking(4)
                .foregroundStyle(Brew.lens.opacity(0.55))
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("名刺マスター")
    }

    /// グラスに送る白黒の画像。黒地に白いフレームと文字（グラスでは白が光る）
    @MainActor
    static func glassImage(width: Int = 340, height: Int = 260) -> CGImage? {
        let view = ZStack {
            Color.black
            GlassesMark(frame: Color.white, ink: Color.white, rivet: .black, rimScale: 0.8)
                .padding(8)
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.cgImage
    }
}
