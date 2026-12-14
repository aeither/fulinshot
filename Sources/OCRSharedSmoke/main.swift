import CoreGraphics
import Foundation
import OCRShared

/// Runnable without Xcode / XCTest. `swift run OCRSharedSmoke`
@main
enum OCRSharedSmoke {
    static func main() {
        var failed = 0
        func check(_ name: String, _ ok: Bool) {
            if ok {
                print("ok  \(name)")
            } else {
                print("FAIL \(name)")
                failed += 1
            }
        }

        let ids = VisionOCR.recognitionLanguageIdentifiers
        check("languages include zh", ids.contains(where: { $0.hasPrefix("zh") }))
        check("languages include vi", ids.contains(where: { $0.hasPrefix("vi") }))
        check("languages include en", ids.contains(where: { $0.hasPrefix("en") }))
        check("userLanguages == recognitionLanguageIdentifiers",
              VisionOCR.userLanguages() == ids)

        let resolved = VisionOCR.recognitionLanguages(
            preferred: ["zh-Hans", "vi-VT", "en-US"],
            supported: ["zh-Hans", "zh-Hant", "vi-VT", "en-US", "fr-FR"])
        check("recognitionLanguages order", resolved == ["zh-Hans", "vi-VT", "en-US"])

        check("small crop upscales 2x",
              abs(OCRServicePixels.recognitionScale(forImageWidth: 400, height: 80) - 2) < 0.001)
        check("large image stays 1x",
              abs(OCRServicePixels.recognitionScale(forImageWidth: 1920, height: 1080) - 1) < 0.001)

        if let small = blank(width: 320, height: 64),
           let packed = OCRServicePixels.pack(small) {
            check("pack doubles small", packed.width == 640 && packed.height == 128)
        } else {
            check("pack doubles small", false)
        }

        if let large = blank(width: 1600, height: 900),
           let packed = OCRServicePixels.pack(large) {
            check("pack leaves large", packed.width == 1600 && packed.height == 900)
        } else {
            check("pack leaves large", false)
        }

        check("qr https", QRCodePayload(value: "https://fulin.labs").url != nil)
        check("qr reject plain", QRCodePayload(value: "not a url").url == nil)

        let text = "AB CD"
        let boxes: [CGRect?] = [
            CGRect(x: 0, y: 0, width: 0.1, height: 0.2),
            CGRect(x: 0.1, y: 0, width: 0.1, height: 0.2),
            nil,
            CGRect(x: 0.3, y: 0, width: 0.1, height: 0.2),
            CGRect(x: 0.4, y: 0, width: 0.1, height: 0.2),
        ]
        let union = OCRCharacterBoxes.union(text: text, boxes: boxes, range: text.range(of: "AB")!)
        check("character box union", union == CGRect(x: 0, y: 0, width: 0.2, height: 0.2))

        if failed == 0 {
            print("All OCRShared smoke checks passed.")
        } else {
            print("\(failed) check(s) failed.")
            exit(1)
        }
    }

    private static func blank(width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
