import SwiftUI

/// メガネのレンズの形。上辺はまっすぐ（ブロウ）、外側の上が少し張り出し、下に向かって丸くすぼまる。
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
        path.move(to: p(0.10, 0))
        path.addLine(to: p(0.90, 0))
        path.addQuadCurve(to: p(1.0, 0.14), control: p(1.0, 0))          // 鼻側の上の角
        path.addCurve(to: p(0.66, 1), control1: p(1.0, 0.70), control2: p(0.90, 1))
        path.addLine(to: p(0.36, 1))
        path.addCurve(to: p(0.0, 0.20), control1: p(0.10, 1), control2: p(-0.01, 0.62))
        path.addQuadCurve(to: p(0.10, 0), control: p(0.0, 0))           // 外側の上の角
        path.closeSubpath()
        return path
    }
}

/// レンズ 2 枚、ブリッジ、鼻パッド、つるの付け根まで描いたメガネ。
/// 全体の縦横比は 1000:400。文字は左レンズに「名刺」、右レンズに「マスター」。
struct GlassesMark<Frame: ShapeStyle, Ink: ShapeStyle>: View {
    var frame: Frame
    var ink: Ink
    var lineScale: CGFloat = 1
    var glow: Color = .clear

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 1000
            let lens = CGSize(width: 380 * s, height: 290 * s)
            let leftX = 70 * s, rightX = 550 * s, top = 70 * s
            let line = 16 * s * lineScale
            ZStack(alignment: .topLeading) {
                // つるの付け根（外側に少しだけ）
                Path { p in
                    p.move(to: CGPoint(x: leftX + 6 * s, y: top + 18 * s))
                    p.addLine(to: CGPoint(x: 8 * s, y: top + 6 * s))
                    p.move(to: CGPoint(x: rightX + lens.width - 6 * s, y: top + 18 * s))
                    p.addLine(to: CGPoint(x: 992 * s, y: top + 6 * s))
                }
                .stroke(frame, style: StrokeStyle(lineWidth: line * 0.8, lineCap: .round))

                // レンズ
                LensShape(noseOnRight: true)
                    .stroke(frame, style: StrokeStyle(lineWidth: line, lineJoin: .round))
                    .frame(width: lens.width, height: lens.height)
                    .offset(x: leftX, y: top)
                LensShape(noseOnRight: false)
                    .stroke(frame, style: StrokeStyle(lineWidth: line, lineJoin: .round))
                    .frame(width: lens.width, height: lens.height)
                    .offset(x: rightX, y: top)

                // ブロウ（上の太いふち）とブリッジ
                Path { p in
                    p.move(to: CGPoint(x: leftX + 30 * s, y: top))
                    p.addLine(to: CGPoint(x: leftX + lens.width - 20 * s, y: top))
                    p.move(to: CGPoint(x: rightX + 20 * s, y: top))
                    p.addLine(to: CGPoint(x: rightX + lens.width - 30 * s, y: top))
                }
                .stroke(frame, style: StrokeStyle(lineWidth: line * 1.8, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: leftX + lens.width - 4 * s, y: top + 34 * s))
                    p.addQuadCurve(to: CGPoint(x: rightX + 4 * s, y: top + 34 * s),
                                   control: CGPoint(x: 500 * s, y: top - 22 * s))
                }
                .stroke(frame, style: StrokeStyle(lineWidth: line * 1.1, lineCap: .round))

                // 鼻パッド（ブリッジの下、左右に小さな楕円）と、それを支える足
                ForEach([-1.0, 1.0], id: \.self) { side in
                    let cx = 500 * s + CGFloat(side) * 30 * s
                    Path { p in
                        p.move(to: CGPoint(x: 500 * s + CGFloat(side) * 44 * s, y: top + 36 * s))
                        p.addQuadCurve(to: CGPoint(x: cx, y: top + 112 * s),
                                       control: CGPoint(x: 500 * s + CGFloat(side) * 22 * s, y: top + 66 * s))
                    }
                    .stroke(frame, style: StrokeStyle(lineWidth: line * 0.45, lineCap: .round))
                    Ellipse()
                        .stroke(frame, lineWidth: line * 0.6)
                        .frame(width: 30 * s, height: 58 * s)
                        .rotationEffect(.degrees(side * 18))
                        .position(x: cx, y: top + 140 * s)
                }

                // 文字
                Text("名刺")
                    .font(.system(size: 120 * s, weight: .heavy, design: .rounded))
                    .foregroundStyle(ink)
                    .frame(width: lens.width, height: lens.height * 0.86)
                    .offset(x: leftX, y: top)
                Text("マスター")
                    .font(.system(size: 84 * s, weight: .heavy, design: .rounded))
                    .foregroundStyle(ink)
                    .minimumScaleFactor(0.5).lineLimit(1)
                    .frame(width: lens.width * 0.86, height: lens.height * 0.86)
                    .offset(x: rightX + lens.width * 0.07, y: top)
            }
            .shadow(color: glow, radius: 8 * s * 10)
        }
        .aspectRatio(1000.0 / 400.0, contentMode: .fit)
    }
}

/// 待ち受けも会話モードもしていないときのタイトル
struct TitleLens: View {
    var body: some View {
        VStack(spacing: 10) {
            GlassesMark(
                frame: LinearGradient(colors: [Brew.lens, Brew.lens.opacity(0.7), Brew.caramel.opacity(0.9)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing),
                ink: Brew.lens,
                glow: Brew.lens.opacity(0.45))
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

    /// グラスに送る白黒の画像。黒地に白い線と文字（グラスでは白が光る）
    @MainActor
    static func glassImage(width: Int = 500, height: Int = 220) -> CGImage? {
        let view = ZStack {
            Color.black
            GlassesMark(frame: Color.white, ink: Color.white, lineScale: 1.15)
                .padding(.horizontal, 6)
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.cgImage
    }
}
