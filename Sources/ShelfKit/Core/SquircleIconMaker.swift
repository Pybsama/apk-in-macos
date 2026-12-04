import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pure thread-safe CoreGraphics / CoreText macOS `.icns` icon generator.
/// Never calls AppKit `NSImage.lockFocus()` off the main thread.
public enum SquircleIconMaker {
    public static func buildICNS(from imagePath: String?, fallbackName: String, to icnsURL: URL) async throws {
        let master = try renderMasterCGImage(from: imagePath, fallbackName: fallbackName, size: 1024)

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("shelf-icon-\(UUID().uuidString)")
        let iconset = tmp.appendingPathComponent("AppIcon.iconset")
        try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // Render each unique pixel size once and share PNG bytes across @1x/@2x aliases (7 renders instead of 10).
        var pngBySize: [Int: Data] = [:]
        for px in [16, 32, 64, 128, 256, 512, 1024] {
            pngBySize[px] = try encodePNG(image: master, size: px)
        }

        let entries: [(String, Int)] = [
            ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
            ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
            ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
            ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
            ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
        ]
        for (file, px) in entries {
            try pngBySize[px]!.write(to: iconset.appendingPathComponent(file))
        }

        try fm.createDirectory(at: icnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let res = try await ShellCommand.run("/usr/bin/iconutil", args: ["-c", "icns", iconset.path, "-o", icnsURL.path], timeout: 20)
        guard res.ok else {
            throw NSError(domain: "SquircleIconMaker", code: Int(res.exitCode), userInfo: [NSLocalizedDescriptionKey: res.stderr])
        }
    }

    private static func loadCGImage(at path: String) -> CGImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private static func makeContext(size: Int) throws -> CGContext {
        guard let ctx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "SquircleIconMaker", code: 1)
        }
        ctx.interpolationQuality = .high
        return ctx
    }

    private static func renderMasterCGImage(from imagePath: String?, fallbackName: String, size: Int) throws -> CGImage {
        let ctx = try makeContext(size: size)
        let dim = CGFloat(size)
        let inset = dim * 0.09
        let rect = CGRect(x: inset, y: inset, width: dim - inset * 2, height: dim - inset * 2)
        let radius = rect.width * 0.23
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let cream = CGColor(srgbRed: 0.996, green: 0.990, blue: 0.974, alpha: 1)

        if let pathStr = imagePath, let srcImage = loadCGImage(at: pathStr) {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -dim * 0.015), blur: dim * 0.032, color: CGColor(gray: 0, alpha: 0.24))
            ctx.addPath(path)
            ctx.setFillColor(cream)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            ctx.setFillColor(cream)
            ctx.fill(rect)
            ctx.draw(srcImage, in: rect)
            ctx.restoreGState()
        } else {
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            let tones: [(CGColor, CGColor)] = [
                (CGColor(srgbRed: 0.78, green: 0.58, blue: 0.28, alpha: 1), CGColor(srgbRed: 0.88, green: 0.72, blue: 0.44, alpha: 1)),
                (CGColor(srgbRed: 0.34, green: 0.56, blue: 0.44, alpha: 1), CGColor(srgbRed: 0.50, green: 0.72, blue: 0.58, alpha: 1)),
                (CGColor(srgbRed: 0.32, green: 0.46, blue: 0.66, alpha: 1), CGColor(srgbRed: 0.48, green: 0.63, blue: 0.80, alpha: 1)),
                (CGColor(srgbRed: 0.68, green: 0.42, blue: 0.38, alpha: 1), CGColor(srgbRed: 0.82, green: 0.58, blue: 0.52, alpha: 1))
            ]
            let hash = fallbackName.utf8.reduce(5381) { ($0 &<< 5) &+ $0 &+ Int($1) }
            let pair = tones[abs(hash) % tones.count]
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [pair.0, pair.1] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
            }
            ctx.restoreGState()

            let trimmed = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
            let ch = trimmed.isEmpty ? "A" : String(trimmed.prefix(1)).uppercased()
            let font = CTFontCreateUIFontForLanguage(.system, rect.width * 0.46, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, rect.width * 0.46, nil)
            let attr = CFAttributedStringCreate(nil, ch as CFString, [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(srgbRed: 1, green: 0.992, blue: 0.976, alpha: 1)
            ] as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attr)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            ctx.textPosition = CGPoint(
                x: rect.midX - bounds.midX,
                y: rect.midY - bounds.midY
            )
            CTLineDraw(line, ctx)
        }

        guard let out = ctx.makeImage() else {
            throw NSError(domain: "SquircleIconMaker", code: 2)
        }
        return out
    }

    private static func encodePNG(image: CGImage, size: Int) throws -> Data {
        let rendered: CGImage
        if image.width == size && image.height == size {
            rendered = image
        } else {
            let ctx = try makeContext(size: size)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            guard let scaled = ctx.makeImage() else {
                throw NSError(domain: "SquircleIconMaker", code: 3)
            }
            rendered = scaled
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "SquircleIconMaker", code: 4)
        }
        CGImageDestinationAddImage(dest, rendered, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "SquircleIconMaker", code: 5)
        }
        return data as Data
    }
}
