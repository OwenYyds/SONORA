import SwiftUI
import UIKit

// MARK: - Metal 歌词舞台依赖的最小模型（移植自 GlowMusic）

enum LyricFormat: String, Codable {
    case ttml
    case yrc
    case lrc
}

enum ChineseScriptMode: String, Codable, CaseIterable, Identifiable {
    case original
    case simplified
    case traditional

    var id: String { rawValue }
}

enum StageRenderProfile: String, Codable, CaseIterable, Identifiable {
    case balanced
    case cool
    case ultra

    var id: String { rawValue }
}

struct AlbumPalette: Equatable {
    var colors: [Color]
    var highlight: Color
    var highlightHex: String

    static let defaultDarkVelvet = AlbumPalette(
        colors: [
            Color(hex: "#1C1B33"),
            Color(hex: "#30234A"),
            Color(hex: "#192B44"),
            Color(hex: "#3D223C"),
            Color(hex: "#141D2E"),
            Color(hex: "#2B3252"),
        ],
        highlight: Color(hex: "#FF5A78"),
        highlightHex: "#FF5A78"
    )

    static func fromHexes(highlightHex: String, colors hexes: [String]) -> AlbumPalette {
        var parsed = hexes.map { Color(hex: $0) }
        while parsed.count < 6 { parsed.append(parsed.last ?? Color(hex: "#1C1B33")) }
        return AlbumPalette(colors: Array(parsed.prefix(6)), highlight: Color(hex: highlightHex), highlightHex: highlightHex)
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r, g, b, a: Double
        switch cleaned.count {
        case 8:
            r = Double((value >> 24) & 0xFF) / 255
            g = Double((value >> 16) & 0xFF) / 255
            b = Double((value >> 8) & 0xFF) / 255
            a = Double(value & 0xFF) / 255
        default:
            r = Double((value >> 16) & 0xFF) / 255
            g = Double((value >> 8) & 0xFF) / 255
            b = Double(value & 0xFF) / 255
            a = 1
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

/// 从封面提取配色（这里用平均色 + 少量色阶，够用且便宜）
enum ArtworkCacheActor {
    static func extractPalette(from image: UIImage) -> AlbumPalette {
        guard let cg = image.cgImage else { return .defaultDarkVelvet }
        let width = 12
        let height = 12
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return .defaultDarkVelvet }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        var r = 0.0, g = 0.0, b = 0.0, count = 0.0
        var hexes: [String] = []
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let rr = Double(pixels[index]) / 255
            let gg = Double(pixels[index + 1]) / 255
            let bb = Double(pixels[index + 2]) / 255
            r += rr; g += gg; b += bb; count += 1
            if hexes.count < 6, Int(count) % 24 == 0 {
                hexes.append(String(format: "#%02X%02X%02X",
                                    Int(rr * 255), Int(gg * 255), Int(bb * 255)))
            }
        }
        guard count > 0 else { return .defaultDarkVelvet }
        r /= count; g /= count; b /= count
        let highlight = String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
        var colors = hexes
        while colors.count < 6 { colors.append(highlight) }
        return AlbumPalette.fromHexes(highlightHex: highlight, colors: colors)
    }
}
