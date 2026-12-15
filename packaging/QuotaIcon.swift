import CoreGraphics
import Foundation
import ImageIO

// Draw each Finder size at build time. No icon generation runs on the user's Mac.
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func render(_ pixels: Int, to file: URL) throws {
    guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    // Solid scanlines avoid the high-entropy dithering of a large gradient.
    func gradient(_ top: [CGFloat], _ bottom: [CGFloat], from high: CGFloat, to low: CGFloat) {
        context.saveGState()
        context.setShouldAntialias(false)
        for row in 0..<pixels {
            let y = CGFloat(row) / scale
            let t = max(0, min(1, (y - low) / (high - low)))
            let rgb = zip(top, bottom).map { $1 + t * ($0 - $1) }
            context.setFillColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: 1024, height: 1 / scale))
        }
        context.restoreGState()
    }

    let base = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -13 * scale), blur: 25 * scale,
                      color: CGColor(gray: 0, alpha: 0.25))
    context.addPath(base)
    context.fillPath()
    context.restoreGState()
    context.addPath(base)
    context.clip()
    gradient([0.09, 0.29, 0.32], [0.025, 0.075, 0.15], from: 920, to: 110)
    context.addPath(base)
    context.setStrokeColor(CGColor(gray: 1, alpha: 0.14))
    context.setLineWidth(10)
    context.strokePath()

    let center = CGPoint(x: 512, y: 512)
    let radius: CGFloat = 277
    context.setLineWidth(pixels <= 32 ? 96 : 86)
    context.setLineCap(.round)
    context.setStrokeColor(CGColor(gray: 1, alpha: 0.16))
    context.strokeEllipse(in: CGRect(x: 235, y: 235, width: 554, height: 554))
    context.saveGState()
    context.addArc(center: center, radius: radius, startAngle: .pi / 2,
                   endAngle: 2.04 * .pi, clockwise: false)
    context.replacePathWithStrokedPath()
    context.clip()
    gradient([0.42, 1, 0.71], [0.04, 0.76, 0.62], from: 770, to: 215)
    context.restoreGState()

    context.setStrokeColor(CGColor(gray: 1, alpha: 0.98))
    context.setLineWidth(pixels <= 32 ? 68 : 60)
    for (index, height) in [CGFloat(55), 129, 210].enumerated() {
        let x = 408 + CGFloat(index) * 104
        context.move(to: CGPoint(x: x, y: 423))
        context.addLine(to: CGPoint(x: x, y: 423 + height))
        context.strokePath()
    }
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        try render(size * scale, to: folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
