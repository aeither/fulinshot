import AppKit

/// App icon: rounded square + crop corners + F (matches menu-bar mark, with color).
func drawAppIcon(into ctx: CGContext, size: CGFloat) {
    let s = size
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    // Background — Fulin Labs dark slate
    let radius = s * 0.223  // macOS icon squircle-ish
    let bg = CGRect(x: 0, y: 0, width: s, height: s)
    let path = CGPath(roundedRect: bg, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.setFillColor(CGColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1)) // #0b0e14
    ctx.addPath(path)
    ctx.fillPath()

    // Foreground mark in near-white
    ctx.setFillColor(CGColor(red: 0.902, green: 0.929, blue: 0.969, alpha: 1)) // #e6edf7

    let unit = s / 22.0
    let t = 2.0 * unit
    let L = 5.5 * unit
    let m = 3.2 * unit

    func bracket(x: CGFloat, y: CGFloat, flipX: Bool, flipY: Bool) {
        let hx = flipX ? x - L : x
        let hy = flipY ? y - t : y
        ctx.fill(CGRect(x: hx, y: hy, width: L, height: t))
        let vx = flipX ? x - t : x
        let vy = flipY ? y - L : y
        ctx.fill(CGRect(x: vx, y: vy, width: t, height: L))
    }
    let top = s - m
    let bot = m
    bracket(x: m, y: top, flipX: false, flipY: true)
    bracket(x: s - m, y: top, flipX: true, flipY: true)
    bracket(x: m, y: bot, flipX: false, flipY: false)
    bracket(x: s - m, y: bot, flipX: true, flipY: false)

    let fw = 5.6 * unit
    let fh = 9.2 * unit
    let fx = (s - fw) / 2 - 0.15 * unit
    let fy = (s - fh) / 2
    let stem = 2.05 * unit
    ctx.fill(CGRect(x: fx, y: fy, width: stem, height: fh))
    ctx.fill(CGRect(x: fx, y: fy + fh - stem, width: fw, height: stem))
    ctx.fill(CGRect(x: fx, y: fy + fh * 0.48, width: fw * 0.78, height: stem * 0.92))
}

func writeIcon(px: Int, path: String) {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    drawAppIcon(into: ctx, size: CGFloat(px))
    let cg = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cg)
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
    print("wrote", path)
}

let out = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "/Users/giovannifulin/Documents/fulinshot/Resources/AppIcon.iconset"

// iconutil expects these exact names (1x + @2x for each point size).
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16" + "@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32" + "@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128" + "@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256" + "@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512" + "@2x.png"),
]
for (px, name) in sizes {
    writeIcon(px: px, path: (out as NSString).appendingPathComponent(name))
}
