import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let size = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 1024
let mode = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "icon"

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let all: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
}

func polygon(_ points: [CGPoint], radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let mid = { (a: CGPoint, b: CGPoint) in CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
    path.move(to: mid(points[points.count - 1], points[0]))
    for i in points.indices {
        let corner = points[i], next = points[(i + 1) % points.count]
        path.addArc(tangent1End: corner, tangent2End: mid(corner, next), radius: radius)
    }
    path.closeSubpath()
    return path
}

func clipped(_ ctx: CGContext, _ path: CGPath, _ draw: () -> Void) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    draw()
    ctx.restoreGState()
}

func drawArtwork(_ ctx: CGContext, in body: CGRect, cornerRadius: CGFloat) {
    let u = body.width / 824
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: body.minX + x * u, y: body.minY + y * u) }

    let shape = CGPath(roundedRect: body, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    if mode == "icon" {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12 * u), blur: 26 * u, color: color(0x000000, 0.45))
        ctx.addPath(shape)
        ctx.setFillColor(color(0x161618))
        ctx.fillPath()
        ctx.restoreGState()
    }

    let center = p(420, 452)
    let radius: CGFloat = 268 * u
    let disc = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2), transform: nil)
    let tail = CGMutablePath()
    tail.move(to: p(206, 330))
    tail.addCurve(to: p(176, 198), control1: p(196, 278), control2: p(184, 236))
    tail.addQuadCurve(to: p(198, 184), control: p(176, 176))
    tail.addCurve(to: p(318, 236), control1: p(240, 204), control2: p(280, 222))
    tail.closeSubpath()
    let raw = disc.union(tail)
    let strokeWidth = 46 * u
    let rawBounds = raw.boundingBoxOfPath.insetBy(dx: -strokeWidth / 2, dy: -strokeWidth / 2)
    let frame = body.insetBy(dx: 82 * u, dy: 82 * u)
    let grow = min(frame.width / rawBounds.width, frame.height / rawBounds.height)
    var fit = CGAffineTransform(translationX: frame.midX, y: frame.midY).scaledBy(x: grow, y: grow).translatedBy(x: -rawBounds.midX, y: -rawBounds.midY)
    let bubble = raw.copy(using: &fit)!
    let top: CGFloat = 720, bottom: CGFloat = 184, left: CGFloat = 152, right: CGFloat = 688

    let boltCenter = p(420, 452).applying(fit)
    let boltScale = 9.6 * u * grow / 1.13
    let boltPoints: [(CGFloat, CGFloat)] = [(5, 21), (-12, -1), (-0.5, -1), (-5, -21), (12, 2.5), (0.5, 2.5)]
    let bolt = polygon(boltPoints.map { CGPoint(x: boltCenter.x + $0.0 * boltScale, y: boltCenter.y + $0.1 * boltScale) }, radius: 1.5 * boltScale)

    let neon = gradient([color(0xC2FF7F), color(0x2BE38A), color(0x14C9AE)], [0, 0.5, 1])

    clipped(ctx, shape) {
        ctx.drawLinearGradient(gradient([color(0x2C2C2F), color(0x1E1E21), color(0x141416)], [0, 0.55, 1]), start: p(412, 824), end: p(412, 0), options: all)
        ctx.drawRadialGradient(gradient([color(0x2BE38A, 0.24), color(0x2BE38A, 0)], [0, 1]), startCenter: p(412, 450), startRadius: 0, endCenter: p(412, 450), endRadius: 430 * u, options: [])

        clipped(ctx, bubble) {
            ctx.drawLinearGradient(gradient([color(0x2BE38A, 0.12), color(0x2BE38A, 0.02)], [0, 1]), start: p(412, top), end: p(412, bottom), options: all)
        }

        let outline = bubble.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 4)
        for (path, blur) in [(outline as CGPath, 52 * u), (bolt, 64 * u)] {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: blur, color: color(0x2BE38A, 0.9))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            clipped(ctx, path) {
                ctx.drawLinearGradient(neon, start: p(left, top), end: p(right, 150), options: all)
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        let core = bubble.copy(strokingWithWidth: 12 * u, lineCap: .round, lineJoin: .round, miterLimit: 4)
        clipped(ctx, core) {
            ctx.setFillColor(color(0xF2FFF6, 0.85))
            ctx.fill(body)
        }
        clipped(ctx, bolt) {
            ctx.drawLinearGradient(gradient([color(0xFFFFFF, 0.55), color(0xFFFFFF, 0)], [0, 1]), start: p(412, 620), end: p(412, 440), options: [])
        }

        ctx.drawLinearGradient(gradient([color(0xFFFFFF, 0.08), color(0xFFFFFF, 0)], [0, 1]), start: p(412, 824), end: p(412, 560), options: [])
    }

    if mode == "icon" || mode == "logo" {
        clipped(ctx, shape) {
            ctx.addPath(shape)
            ctx.setLineWidth(5 * u)
            ctx.setStrokeColor(color(0xFFFFFF, 0.14))
            ctx.strokePath()
        }
    }
}

let master = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
switch mode {
case "full":
    drawArtwork(master, in: CGRect(x: 0, y: 0, width: 1024, height: 1024), cornerRadius: 0)
case "logo":
    drawArtwork(master, in: CGRect(x: 0, y: 0, width: 1024, height: 1024), cornerRadius: 230)
default:
    drawArtwork(master, in: CGRect(x: 100, y: 100, width: 824, height: 824), cornerRadius: 186)
}
let full = master.makeImage()!

let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.interpolationQuality = .high
context.draw(full, in: CGRect(x: 0, y: 0, width: size, height: size))

let image = context.makeImage()!
let destination = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(destination, image, nil)
CGImageDestinationFinalize(destination)
