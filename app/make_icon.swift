import AppKit

let out = CommandLine.arguments[1]
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

let inset: CGFloat = 100
let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(colors: [
    NSColor(calibratedRed: 0.36, green: 0.30, blue: 0.98, alpha: 1),
    NSColor(calibratedRed: 0.10, green: 0.55, blue: 1.00, alpha: 1),
])!.draw(in: path, angle: -60)

let bars: [CGFloat] = [0.28, 0.52, 0.80, 0.62, 0.95, 0.70, 0.44, 0.60, 0.30]
let barW: CGFloat = 46
let gap: CGFloat = 26
let total = CGFloat(bars.count) * barW + CGFloat(bars.count - 1) * gap
var x = (size - total) / 2
NSColor.white.setFill()
for h in bars {
    let bh = h * 520
    NSBezierPath(roundedRect: NSRect(x: x, y: (size - bh) / 2, width: barW, height: bh), xRadius: barW / 2, yRadius: barW / 2).fill()
    x += barW + gap
}
image.unlockFocus()

let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
