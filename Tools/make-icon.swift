// Draws the MailSmith app icon: one white envelope in front of a fan of coloured ones,
// one per account, gathered into a single inbox.
// Run: swift Tools/make-icon.swift <out.png> [--dev]
import AppKit

let args = CommandLine.arguments
let out = URL(fileURLWithPath: args.count > 1 ? args[1] : "icon.png")
let dev = args.contains("--dev")
let size = 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
let context = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = context
let cg = context.cgContext
// Top-left origin.
cg.translateBy(x: 0, y: CGFloat(size))
cg.scaleBy(x: 1, y: -1)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}
func rounded(_ rect: CGRect, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

// Squircle body (Apple's grid: 824 pt body inside a 1024 canvas) with a soft drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0, 0, 0, 0.35).cgColor)
rgb(0.10, 0.12, 0.22).setFill()
rounded(body, 185).fill()
cg.restoreGState()
rounded(body, 185).addClip()
// Flipped context: the first colour ends up at the bottom.
NSGradient(colors: [rgb(0.09, 0.11, 0.24), rgb(0.20, 0.24, 0.46)])!.draw(in: body, angle: -90)

// The fan: one envelope per account, rotated about the stack's bottom centre.
let card = CGRect(x: 232, y: 330, width: 560, height: 380)
let pivot = CGPoint(x: card.midX, y: card.maxY + 120)
let fan: [(NSColor, CGFloat)] = [
    (rgb(0.96, 0.62, 0.18), -12),
    (rgb(0.22, 0.72, 0.50), 12),
    (rgb(0.33, 0.56, 0.99), -4.5),
    (rgb(0.64, 0.45, 0.98), 4.5),
]
for (color, degrees) in fan {
    cg.saveGState()
    cg.translateBy(x: pivot.x, y: pivot.y)
    cg.rotate(by: degrees * .pi / 180)
    cg.translateBy(x: -pivot.x, y: -pivot.y - 54)
    cg.setShadow(offset: CGSize(width: 0, height: -4), blur: 14, color: rgb(0, 0, 0, 0.30).cgColor)
    color.setFill()
    rounded(card, 46).fill()
    cg.restoreGState()
}

// The front envelope.
let front = card.offsetBy(dx: 0, dy: 26)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: rgb(0, 0, 0, 0.40).cgColor)
rgb(0.97, 0.98, 1.0).setFill()
rounded(front, 46).fill()
cg.restoreGState()

cg.saveGState()
rounded(front, 46).addClip()
NSGradient(colors: [rgb(0.90, 0.92, 0.98), rgb(1, 1, 1)])!.draw(in: front, angle: -90)
// Side folds, from the bottom corners up to the centre.
let foldLine = rgb(0.62, 0.67, 0.80)
foldLine.setStroke()
let folds = NSBezierPath()
folds.lineWidth = 12
folds.lineCapStyle = .round
folds.move(to: CGPoint(x: front.minX + 20, y: front.maxY - 20))
folds.line(to: CGPoint(x: front.midX - 92, y: front.midY + 34))
folds.move(to: CGPoint(x: front.maxX - 20, y: front.maxY - 20))
folds.line(to: CGPoint(x: front.midX + 92, y: front.midY + 34))
folds.stroke()
// The flap: a rounded V from the top corners.
let flap = NSBezierPath()
flap.move(to: CGPoint(x: front.minX - 10, y: front.minY - 10))
flap.line(to: CGPoint(x: front.minX + 6, y: front.minY + 24))
flap.line(to: CGPoint(x: front.midX - 44, y: front.midY + 44))
flap.curve(to: CGPoint(x: front.midX + 44, y: front.midY + 44),
           controlPoint1: CGPoint(x: front.midX - 14, y: front.midY + 70),
           controlPoint2: CGPoint(x: front.midX + 14, y: front.midY + 70))
flap.line(to: CGPoint(x: front.maxX - 6, y: front.minY + 24))
flap.line(to: CGPoint(x: front.maxX + 10, y: front.minY - 10))
flap.close()
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: rgb(0.10, 0.14, 0.34, 0.30).cgColor)
rgb(1, 1, 1).setFill()
flap.fill()
cg.restoreGState()
cg.restoreGState()

if dev {
    cg.saveGState()
    rounded(body, 185).addClip()
    rgb(0.95, 0.45, 0.10).setFill()
    NSBezierPath(rect: CGRect(x: 100, y: 760, width: 824, height: 164)).fill()
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 110, weight: .heavy),
        .foregroundColor: NSColor.white,
        .paragraphStyle: style,
        .kern: 18,
    ]
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
    ("DEV" as NSString).draw(in: CGRect(x: 100, y: 778, width: 824, height: 140), withAttributes: attrs)
    cg.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print("wrote \(out.path)")
