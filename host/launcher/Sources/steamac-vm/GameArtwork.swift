import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

enum GameArtwork {
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let rasterSide = 512

    @MainActor static func image(appid: Int, title: String, data: Data?) -> CGImage {
        let art = data.flatMap(decode)
        let context = bitmap(side: rasterSide)!
        let side = CGFloat(rasterSide)
        let square = CGRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.045, dy: side * 0.045)
        let radius = square.width * 0.225
        let outline = CGPath(roundedRect: square, cornerWidth: radius, cornerHeight: radius, transform: nil)

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -side * 0.011), blur: side * 0.025,
                          color: CGColor(gray: 0, alpha: 0.27))
        context.setFillColor(red: 0.075, green: 0.085, blue: 0.12, alpha: 1)
        context.addPath(outline)
        context.fillPath()
        context.restoreGState()

        context.addPath(outline)
        context.clip()
        if let art {
            // Fill the square without stretching (or allocating a separate crop).
            draw(art, in: context, side: square.width, center: CGPoint(x: square.midX, y: square.midY), fill: true)
        } else {
            drawFallback(appid: appid, title: title, square: square, in: context)
        }
        context.setStrokeColor(gray: 1, alpha: 0.20)
        context.setLineWidth(side * 0.012)
        context.addPath(outline)
        context.strokePath()
        return context.makeImage()!
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard data.count <= 256 * 1024 else { return nil }
        let format: UTType
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            format = .png
        } else if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            format = .jpeg
        } else {
            return nil
        }

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source), type as String == format.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(width), (1...4096).contains(height), width * height <= 2048 * 2048
        else { return nil }

        // The thumbnail cap limits the output; checking source pixels first also limits
        // the work of decoders that have to inflate the full image before resizing it.
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2 * rasterSide,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
        return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete ? thumbnail : nil
    }

    private static func drawFallback(appid: Int, title: String, square: CGRect, in context: CGContext) {
        // A multiplicative hash spreads nearby Steam IDs across the color wheel.
        let bits = UInt64(truncatingIfNeeded: appid) &* 0x9E3779B97F4A7C15
        let hue = CGFloat(bits >> 48) / 65_536
        let light = NSColor(hue: hue, saturation: 0.67, brightness: 0.62, alpha: 1).cgColor
        let dark = NSColor(hue: (hue + 0.095).truncatingRemainder(dividingBy: 1),
                           saturation: 0.76, brightness: 0.29, alpha: 1).cgColor
        let gradient = CGGradient(colorsSpace: colorSpace, colors: [light, dark] as CFArray, locations: nil)!
        context.drawLinearGradient(gradient, start: CGPoint(x: square.minX, y: square.maxY),
                                   end: CGPoint(x: square.maxX, y: square.minY), options: [])

        let gloss = CGGradient(colorsSpace: colorSpace, colors: [CGColor(gray: 1, alpha: 0.16),
                                                                CGColor(gray: 1, alpha: 0)] as CFArray,
                               locations: nil)!
        let highlight = CGPoint(x: square.minX + square.width * 0.24, y: square.maxY)
        context.drawRadialGradient(gloss, startCenter: highlight, startRadius: 0,
                                   endCenter: highlight, endRadius: square.width * 0.80, options: [])

        drawText(initials(title, appid: appid), in: square.insetBy(dx: square.width * 0.165, dy: square.height * 0.30),
                 context: context)
    }

    // The glass controller has larger lettering than the app icon for Finder and Dock sizes.
    private static let shortcutBadge: CGImage? = {
        guard let url = Bundle.main.url(forResource: "ShortcutBadge", withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }()

    private static func drawText(_ string: String, in rect: CGRect, context: CGContext) {
        let text = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): NSFont.systemFont(ofSize: rect.height * 1.4, weight: .heavy),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard !bounds.isEmpty else { return }
        let scale = min(1, rect.width / bounds.width, rect.height / bounds.height)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -rect.width * 0.012), blur: rect.width * 0.035,
                          color: CGColor(gray: 0, alpha: 0.42))
        context.translateBy(x: rect.midX, y: rect.midY)
        context.scaleBy(x: scale, y: scale)
        context.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func initials(_ title: String, appid: Int) -> String {
        var result = ""
        var count = 0
        var wordStart = true
        for character in title {
            if character.isLetter || character.isNumber {
                if wordStart {
                    result += String(character).uppercased()
                    count += 1
                    if count == 2 { break }
                }
                wordStart = false
            } else if character != "'" && character != "’" {
                wordStart = true
            }
        }
        return result.isEmpty ? String(String(appid.magnitude).suffix(2)) : result
    }

    private static func bitmap(side: Int) -> CGContext? {
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.interpolationQuality = .high
        return context
    }

    private static func draw(_ image: CGImage, in context: CGContext, side: CGFloat, center: CGPoint, fill: Bool) {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let scale = side / (fill ? min(width, height) : max(width, height))
        context.draw(image, in: CGRect(x: center.x - width * scale / 2, y: center.y - height * scale / 2,
                                       width: width * scale, height: height * scale))
    }

    /// Brand only the exported app, never the game card or its drag preview.
    static func icns(_ image: CGImage) throws -> Data {
        guard let context = bitmap(side: rasterSide) else { throw CocoaError(.fileWriteUnknown) }
        let side = CGFloat(rasterSide)
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let badge = shortcutBadge else { throw CocoaError(.fileReadCorruptFile) }
        let inset = (side / 36).rounded()
        let width = CGFloat(badge.width)
        context.setShadow(offset: CGSize(width: 0, height: -side * 0.008), blur: side * 0.022,
                          color: CGColor(gray: 0, alpha: 0.8))
        context.draw(badge, in: CGRect(x: side - inset - width, y: inset, width: width, height: CGFloat(badge.height)))
        guard let source = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }

        var icon = Data("icns".utf8)
        append(0, to: &icon) // Total container length, including this header.
        // The regular and Retina slots share PNG payloads when their pixel sizes match.
        for (side, types) in [(16, ["icp4"]), (32, ["icp5", "ic11"]), (64, ["ic12"]),
                              (128, ["ic07"]), (256, ["ic08", "ic13"]),
                              (512, ["ic09", "ic14"])] {
            let raster: CGImage
            if source.width == side && source.height == side {
                raster = source
            } else {
                guard let context = bitmap(side: side) else { throw CocoaError(.fileWriteUnknown) }
                let midpoint = CGFloat(side) / 2
                draw(source, in: context, side: CGFloat(side), center: CGPoint(x: midpoint, y: midpoint), fill: false)
                guard let scaled = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
                raster = scaled
            }
            let buffer = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(destination, raster, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            let png = buffer as Data
            for type in types {
                icon.append(contentsOf: type.utf8)
                append(UInt32(png.count + 8), to: &icon)
                icon.append(png)
            }
        }
        var length = UInt32(icon.count).bigEndian
        withUnsafeBytes(of: &length) { icon.replaceSubrange(4..<8, with: $0) }
        return icon
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        var value = value.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
}
