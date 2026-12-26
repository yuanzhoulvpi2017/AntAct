// Generate the native app icon from the same five bars as the panel.
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = size * scale
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let factor = CGFloat(pixels) / 1024
    context.cgContext.scaleBy(x: factor, y: factor)
    let tile = NSBezierPath(
      roundedRect: NSRect(x: 95, y: 95, width: 834, height: 834),
      xRadius: 193, yRadius: 193)
    let shadow = NSShadow()
    shadow.shadowOffset = .init(width: 0, height: -11 * factor)
    shadow.shadowBlurRadius = 18 * factor
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.set()
    NSColor.white.setFill()
    tile.fill()
    context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
    NSGradient(
      starting: NSColor(srgbRed: 0.27, green: 0.56, blue: 0.81, alpha: 1),
      ending: NSColor(srgbRed: 0.025, green: 0.25, blue: 0.49, alpha: 1))!.draw(
        in: tile, angle: -65)
    NSColor.white.withAlphaComponent(0.4).setStroke()
    tile.lineWidth = 5
    tile.stroke()
    for (i, height) in [155, 320, 526, 265, 389].enumerated() {
      let bar = NSRect(x: 230 + 121 * i, y: 512 - height / 2, width: 80, height: height)
      NSBezierPath(roundedRect: bar, xRadius: 40, yRadius: 40).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    let suffix = scale == 2 ? "@2x" : ""
    try rep.representation(using: .png, properties: [:])!.write(
      to: folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
  }
}
