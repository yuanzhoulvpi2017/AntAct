// Draw an offline test window. There is no screen capture or UI automation.
import AppKit

let width = 900, height = 540
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> NSRect {
    NSRect(x: x, y: height - y - h, width: w, height: h)
}
func box(_ bounds: NSRect, _ color: NSColor, _ radius: CGFloat = 0) {
    color.setFill()
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
}
func title(_ text: String, _ bounds: NSRect, _ size: CGFloat, _ color: NSColor) {
    let style: [NSAttributedString.Key: Any] = [.foregroundColor: color, .font: NSFont.systemFont(ofSize: size, weight: .medium)]
    let label = text as NSString
    let extent = label.size(withAttributes: style)
    label.draw(at: NSPoint(x: bounds.midX - extent.width/2, y: bounds.midY - extent.height/2), withAttributes: style)
}

let ink = NSColor(srgbRed: 0.1, green: 0.14, blue: 0.24, alpha: 1)
box(rect(0,0,width,height), .white)
box(rect(0,0,width,68), NSColor(white: 0.94, alpha: 1))
for (index, color) in [NSColor.systemRed, .systemOrange, .systemGreen].enumerated() {
    box(rect(20+index*23,26,14,14), color, 7)
}
title("AntAct    /    File actions", rect(280,0,340,68), 19, ink)
var targets = [String: [Int]]()
for (index, name) in ["Share", "Archive", "Rename", "复制", "取消", "保存"].enumerated() {
    let x = 60 + index%3*270, y = 124 + index/3*186
    let frame = rect(x,y,240,110)
    box(frame, index == 5 ? .systemBlue : NSColor(srgbRed: 0.91, green: 0.94, blue: 0.99, alpha: 1), 14)
    title(name, frame, 26, index == 5 ? .white : ink)
    targets[name] = [x,y,240,110]
}
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: targets))
