import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// To regenerate the bundled artwork, run the script with an existing
// AppIcon.iconset directory, then use macOS iconutil -c icns on that directory.
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

func render(pixels: Int) -> CGImage {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let unit = CGFloat(pixels) / 1024
    context.scaleBy(x: unit, y: unit)
    let bounds = CGRect(x: 75, y: 77, width: 874, height: 874)
    let tile = CGPath(roundedRect: bounds, cornerWidth: 199, cornerHeight: 199, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12 * unit), blur: 18 * unit,
                      color: rgb(0.02, 0.04, 0.07, 0.30))
    context.setFillColor(rgb(0.04, 0.08, 0.10))
    context.addPath(tile)
    context.fillPath()
    context.restoreGState()
    context.addPath(tile)
    context.clip()

    func gradient(_ colors: [CGColor], from start: CGPoint, to end: CGPoint) {
        let paint = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        context.drawLinearGradient(paint, start: start, end: end,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    gradient([rgb(0.13, 0.23, 0.26), rgb(0.035, 0.065, 0.09)],
             from: CGPoint(x: 160, y: 920), to: CGPoint(x: 740, y: 120))
    if pixels >= 64 {
        context.setStrokeColor(rgb(0.70, 0.89, 0.92, 0.13))
        context.setLineWidth(3)
        for n in [280, 425, 570, 715] {
            context.move(to: CGPoint(x: 180, y: n))
            context.addLine(to: CGPoint(x: 842, y: n))
            context.move(to: CGPoint(x: n, y: 220))
            context.addLine(to: CGPoint(x: n, y: 800))
        }
        context.strokePath()
    }

    let trace = CGMutablePath()
    trace.move(to: CGPoint(x: 190, y: 320))
    trace.addCurve(to: CGPoint(x: 390, y: 418), control1: CGPoint(x: 269, y: 320),
                   control2: CGPoint(x: 315, y: 441))
    trace.addQuadCurve(to: CGPoint(x: 487, y: 462), control: CGPoint(x: 448, y: 389))
    trace.addLine(to: CGPoint(x: 617, y: 691))
    trace.addQuadCurve(to: CGPoint(x: 696, y: 688), control: CGPoint(x: 656, y: 764))
    trace.addLine(to: CGPoint(x: 748, y: 599))
    trace.addQuadCurve(to: CGPoint(x: 826, y: 585), control: CGPoint(x: 776, y: 553))

    let fill = CGMutablePath()
    fill.addPath(trace)
    fill.addLine(to: CGPoint(x: 826, y: 220))
    fill.addLine(to: CGPoint(x: 190, y: 220))
    fill.closeSubpath()
    context.saveGState()
    context.addPath(fill)
    context.clip()
    gradient([rgb(0.17, 0.85, 0.73, 0.40), rgb(0.17, 0.85, 0.73, 0)],
             from: CGPoint(x: 0, y: 760), to: CGPoint(x: 0, y: 230))
    context.restoreGState()

    context.setLineJoin(.round)
    context.setLineCap(.round)
    context.setLineWidth(pixels <= 32 ? 67 : 43)
    context.setStrokeColor(rgb(0.32, 0.94, 0.79))
    context.addPath(trace)
    context.strokePath()
    return context.makeImage()!
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let imageURL = folder.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        guard let destination = CGImageDestinationCreateWithURL(
            imageURL as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else {
            fatalError("Не удалось создать файл \(imageURL.path)")
        }
        CGImageDestinationAddImage(destination, render(pixels: points * scale), nil)
        guard CGImageDestinationFinalize(destination) else {
            fatalError("Не удалось сохранить файл \(imageURL.path)")
        }
    }
}
