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

/// 太いセルフレームのメガネ（つるなし）。レンズ 2 枚、ブリッジ、鼻パッド、外側上の飾り鋲。
/// 全体の縦横比は 1000:420。文字は左レンズに「名刺」、右レンズに「マスター」。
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
            let lens = CGSize(width: 390 * s, height: 300 * s)
            let leftX = 68 * s, rightX = 542 * s, top = 70 * s
            let rim = 26 * s * rimScale
            ZStack(alignment: .topLeading) {
                // 外側上の飾り（ヨロイ）と飾り鋲
                ForEach([true, false], id: \.self) { left in
                    let x = left ? leftX - 52 * s : rightX + lens.width - 18 * s
                    EndPieceShape(onLeft: left)
                        .fill(frame)
                        .frame(width: 70 * s, height: 92 * s)
                        .offset(x: x, y: top + 12 * s)
                    ForEach([0.0, 1.0], id: \.self) { i in
                        Circle().fill(rivet)
                            .frame(width: 13 * s, height: 13 * s)
                            .position(x: x + (left ? 24 + i * 22 : 46 - i * 22) * s, y: top + 46 * s)
                    }
                }

                // レンズの縁（太いセルフレーム）
                LensShape(noseOnRight: true)
                    .stroke(frame, style: StrokeStyle(lineWidth: rim, lineJoin: .round))
                    .frame(width: lens.width, height: lens.height)
                    .offset(x: leftX, y: top)
                LensShape(noseOnRight: false)
                    .stroke(frame, style: StrokeStyle(lineWidth: rim, lineJoin: .round))
                    .frame(width: lens.width, height: lens.height)
                    .offset(x: rightX, y: top)

                // ブリッジ（鼻の上で 2 枚をつなぐ）
                Path { p in
                    p.move(to: CGPoint(x: leftX + lens.width - 6 * s, y: top + 62 * s))
                    p.addQuadCurve(to: CGPoint(x: rightX + 6 * s, y: top + 62 * s),
                                   control: CGPoint(x: 500 * s, y: top + 10 * s))
                }
                .stroke(frame, style: StrokeStyle(lineWidth: rim * 0.95, lineCap: .round))

                // 鼻パッド（ブリッジの下、左右に小さな楕円）と、それを支える足
                ForEach([-1.0, 1.0], id: \.self) { side in
                    let cx = 500 * s + CGFloat(side) * 30 * s
                    Path { p in
                        p.move(to: CGPoint(x: 500 * s + CGFloat(side) * 52 * s, y: top + 78 * s))
                        p.addQuadCurve(to: CGPoint(x: cx, y: top + 132 * s),
                                       control: CGPoint(x: 500 * s + CGFloat(side) * 26 * s, y: top + 96 * s))
                    }
                    .stroke(frame, style: StrokeStyle(lineWidth: rim * 0.3, lineCap: .round))
                    Ellipse()
                        .stroke(frame, lineWidth: rim * 0.4)
                        .frame(width: 30 * s, height: 58 * s)
                        .rotationEffect(.degrees(side * 18))
                        .position(x: cx, y: top + 160 * s)
                }

                // 文字
                Text("名刺")
                    .font(.system(size: 120 * s, weight: .heavy, design: .rounded))
                    .foregroundStyle(ink)
                    .frame(width: lens.width, height: lens.height)
                    .offset(x: leftX + 6 * s, y: top + 4 * s)
                Text("マスター")
                    .font(.system(size: 86 * s, weight: .heavy, design: .rounded))
                    .foregroundStyle(ink)
                    .minimumScaleFactor(0.5).lineLimit(1)
                    .frame(width: lens.width * 0.84, height: lens.height)
                    .offset(x: rightX + lens.width * 0.07, y: top + 4 * s)
            }
            .shadow(color: glow, radius: 80 * s)
        }
        .aspectRatio(1000.0 / 420.0, contentMode: .fit)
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
    static func glassImage(width: Int = 500, height: Int = 220) -> CGImage? {
        let view = ZStack {
            Color.black
            GlassesMark(frame: Color.white, ink: Color.white, rivet: .black, rimScale: 0.85)
                .padding(.horizontal, 6)
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.cgImage
    }
}
