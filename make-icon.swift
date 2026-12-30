import AppKit

// 生成 1024×1024 应用图标：暖橙渐变圆角方 + 白色温度计 + 红水银
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let size = 1024
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
rep.size = NSSize(width: size, height: size)
NSGraphicsContext.saveGraphicsState()
guard let gctx = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.current = gctx
let ctx = gctx.cgContext

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(calibratedRed: r, green: g, blue: b, alpha: a)
}
func fillRounded(_ rect: CGRect, _ radius: CGFloat, _ color: NSColor) {
    color.setFill()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
}
func fillCircle(_ c: CGPoint, _ r: CGFloat, _ color: NSColor) {
    color.setFill()
    NSBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)).fill()
}

// 底板：824×824，圆角 186（macOS 图标网格）
let bgRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: 186, yRadius: 186)
bgPath.addClip()
let space = CGColorSpaceCreateDeviceRGB()
let grad = CGGradient(colorsSpace: space,
                      colors: [rgb(1.0, 0.75, 0.38).cgColor, rgb(1.0, 0.34, 0.22).cgColor] as CFArray,
                      locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
let glow = CGGradient(colorsSpace: space,
                      colors: [NSColor(white: 1, alpha: 0.25).cgColor, NSColor(white: 1, alpha: 0).cgColor] as CFArray,
                      locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 380, y: 900), startRadius: 0,
                       endCenter: CGPoint(x: 380, y: 900), endRadius: 620, options: [])
// 底部轻微压暗，增加立体感
let shade = CGGradient(colorsSpace: space,
                       colors: [NSColor(white: 0, alpha: 0).cgColor, NSColor(white: 0, alpha: 0.14).cgColor] as CFArray,
                       locations: [0, 1])!
ctx.drawLinearGradient(shade, start: CGPoint(x: 512, y: 380), end: CGPoint(x: 512, y: 100), options: [])

// 温度计（坐标 y 向上）
let cx: CGFloat = 512
let white = NSColor(calibratedWhite: 1, alpha: 1)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor(calibratedWhite: 0.22, alpha: 0.30)
shadow.shadowBlurRadius = 36
shadow.shadowOffset = NSSize(width: 0, height: -18)
shadow.set()
fillCircle(CGPoint(x: cx, y: 352), 154, white)
fillRounded(CGRect(x: cx - 88, y: 386, width: 176, height: 456), 88, white)
NSGraphicsContext.restoreGraphicsState()

let mercury = rgb(0.95, 0.24, 0.18)
fillCircle(CGPoint(x: cx, y: 352), 96, mercury)
fillRounded(CGRect(x: cx - 25, y: 352, width: 50, height: 378), 25, mercury)
// 球泡高光
fillCircle(CGPoint(x: cx - 34, y: 384), 25, NSColor(white: 1, alpha: 0.30))
// 刻度点
for y in [560.0, 636.0, 712.0] as [CGFloat] {
    fillCircle(CGPoint(x: cx + 52, y: y), 14, rgb(1.0, 0.62, 0.28, 0.9))
}
NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
do {
    try png.write(to: URL(fileURLWithPath: outPath))
    print("icon written: \(outPath)")
} catch {
    print("icon write failed: \(error)")
    exit(1)
}
