import CoreGraphics
import Foundation
import ImageIO
import SaberaAppSDK
import UniformTypeIdentifiers

/// グラスに送るグレースケール画像まわり
enum Pixels {
    /// 黒地のグレースケール描画面を作る。y は上から数える。
    static func canvas(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        return ctx.makeImage()
    }

    /// 1 画素 1 バイト（左上から行優先）にする
    static func gray(_ img: CGImage) -> KotlinByteArray {
        let w = img.width, h = img.height
        var bytes = [UInt8](repeating: 0, count: w * h)
        bytes.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return KotlinByteArray.from(bytes)
    }

    /// Claude に見せる用。白黒反転（白地に黒線）にして PNG の base64 を返す
    static func pngBase64(_ img: CGImage, invert: Bool = true) -> String? {
        var src = img
        if invert, let inv = canvas(img.width, img.height, { ctx in
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
            ctx.setBlendMode(.difference)
            ctx.scaleBy(x: 1, y: -1); ctx.translateBy(x: 0, y: -CGFloat(img.height))
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        }) { src = inv }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, src, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }
}
