import AppKit

/// Draw FulinShot menu-bar template into a bitmap (black on transparent).
func drawIcon(into ctx: CGContext, size: CGFloat) {
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    ctx.setFillColor(CGColor.black)
    let s = size / 22.0  // design units → pixels

    func unit(_ v: CGFloat) -> CGFloat { v * s }

    // Crop bracket thickness and length
    let t = unit(2.0)       // stroke thickness
    let L = unit(5.5)       // arm length
    let m = unit(2.5)       // margin from edge

    // Four L-brackets as filled rects (more reliable than strokes at tiny sizes)
    func bracket(x: CGFloat, y: CGFloat, flipX: Bool, flipY: Bool) {
        // horizontal arm
        let hx = flipX ? x - L : x
        let hy = flipY ? y - t : y
        ctx.fill(CGRect(x: hx, y: hy, width: L, height: t))
        // vertical arm
        let vx = flipX ? x - t : x
        let vy = flipY ? y - L : y
        ctx.fill(CGRect(x: vx, y: vy, width: t, height: L))
    }
    // CoreGraphics y grows up; design y grows down from top — flip
    let top = size - m
    let bot = m
    bracket(x: m, y: top, flipX: false, flipY: true)          // top-left
    bracket(x: size - m, y: top, flipX: true, flipY: true)    // top-right
    bracket(x: m, y: bot, flipX: false, flipY: false)         // bottom-left
    bracket(x: size - m, y: bot, flipX: true, flipY: false)   // bottom-right

    // Bold F monogram, optically centered
    let fw = unit(5.6)
    let fh = unit(9.2)
    let fx = (size - fw) / 2 - unit(0.15)
    let fy = (size - fh) / 2
    let stem = unit(2.05)
    // vertical stem
    ctx.fill(CGRect(x: fx, y: fy, width: stem, height: fh))
    // top bar
    ctx.fill(CGRect(x: fx, y: fy + fh - stem, width: fw, height: stem))
    // middle bar (slightly shorter)
    ctx.fill(CGRect(x: fx, y: fy + fh * 0.48, width: fw * 0.78, height: stem * 0.92))
}

func writePNG(pointSize: CGFloat, scale: CGFloat, path: String) {
    let px = Int((pointSize * scale).rounded())
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // Draw in pixel space
    drawIcon(into: ctx, size: CGFloat(px))
    let cg = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cg)
    rep.size = NSSize(width: pointSize, height: pointSize) // point size for AppKit
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
    print("wrote", path, px, "px")
}

let outDir = "/Users/giovannifulin/Documents/fulinshot/Resources/Images"
writePNG(pointSize: 22, scale: 1, path: outDir + "/StatusBarIcon.png")
writePNG(pointSize: 22, scale: 2, path: outDir + "/diana.y@example.org")
writePNG(pointSize: 22, scale: 3, path: outDir + "/rachel.c@example.org")

// Previews
func preview(bg: NSColor, fg: NSColor, point: CGFloat, path: String) {
    let scale: CGFloat = 4
    let px = Int(point * scale)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(bg.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: px, height: px))
    // draw black icon into temp then tint
    let tctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                         space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    drawIcon(into: tctx, size: CGFloat(px))
    let mask = tctx.makeImage()!
    ctx.saveGState()
    ctx.clip(to: CGRect(x: 0, y: 0, width: px, height: px), mask: mask)
    ctx.setFillColor(fg.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: px, height: px))
    ctx.restoreGState()
    let cg = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cg)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

preview(bg: NSColor(white: 0.92, alpha: 1), fg: .black, point: 128, path: "/tmp/fulinshot-icon/preview-light-128.png")
preview(bg: NSColor(white: 0.18, alpha: 1), fg: .white, point: 128, path: "/tmp/fulinshot-icon/preview-dark-128.png")
preview(bg: NSColor(white: 0.92, alpha: 1), fg: .black, point: 22, path: "/tmp/fulinshot-icon/menubar-light-22.png")
preview(bg: NSColor(white: 0.18, alpha: 1), fg: .white, point: 22, path: "/tmp/fulinshot-icon/menubar-dark-22.png")
print("done")
