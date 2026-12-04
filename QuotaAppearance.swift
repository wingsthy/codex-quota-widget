import AppKit

struct QuotaAppearance: Encodable, Equatable {
    var fontSize: CGFloat = 13
    var normalColor = "systemBlue"
    var warningColor = "systemOrange"
    var criticalColor = "systemRed"
    var percentTextColor = "label"
    var resetTextColor = "secondaryLabel"

    static let standard = QuotaAppearance()
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Codex Quota Overlay", isDirectory: true)
        .appendingPathComponent("appearance.json")

    static func createDefaultFileIfNeeded(at url: URL) throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path) else { return }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(standard).write(to: url, options: .withoutOverwriting)
    }

    static func decode(_ data: Data) throws -> QuotaAppearance {
        let values = try JSONDecoder().decode(Overrides.self, from: data)
        var result = standard
        result.fontSize = values.fontSize ?? result.fontSize
        result.normalColor = values.normalColor ?? result.normalColor
        result.warningColor = values.warningColor ?? result.warningColor
        result.criticalColor = values.criticalColor ?? result.criticalColor
        result.percentTextColor = values.percentTextColor ?? result.percentTextColor
        result.resetTextColor = values.resetTextColor ?? result.resetTextColor
        guard (8...20).contains(result.fontSize),
              [result.normalColor, result.warningColor, result.criticalColor, result.percentTextColor, result.resetTextColor]
                .allSatisfy({ color($0) != nil }) else { throw InvalidAppearance() }
        return result
    }

    func trackColor(remainingPercent: Int?) -> NSColor {
        if remainingPercent == 0 { return Self.color(criticalColor) ?? .systemRed }
        return NSColor.secondaryLabelColor.withAlphaComponent(0.23)
    }

    func progressColor(remainingPercent: Int) -> NSColor {
        if remainingPercent <= 10 { return Self.color(criticalColor) ?? .systemRed }
        if remainingPercent < 30 { return Self.color(warningColor) ?? .systemOrange }
        return Self.color(normalColor) ?? .systemBlue
    }

    static func color(_ value: String) -> NSColor? {
        switch value {
        case "systemBlue": return .systemBlue
        case "systemOrange": return .systemOrange
        case "systemRed": return .systemRed
        case "label": return .labelColor
        case "secondaryLabel": return .secondaryLabelColor
        default:
            let digits = value.dropFirst()
            guard value.hasPrefix("#"), digits.utf8.count == 6,
                  digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let rgb = UInt32(digits, radix: 16) else { return nil }
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    private struct Overrides: Decodable {
        let fontSize: CGFloat?
        let normalColor: String?
        let warningColor: String?
        let criticalColor: String?
        let percentTextColor: String?
        let resetTextColor: String?
    }

    private struct InvalidAppearance: Error {}
}

struct QuotaAppearanceLayout {
    let percentWidth: CGFloat
    let resetWidth: CGFloat
    let dateWidth: CGFloat
    let panelSize: CGSize

    var resetX: CGFloat { 21 + percentWidth + 3 }
    var fittingSizes: [CGSize] {
        [panelSize, CGSize(width: resetX + dateWidth + 3, height: panelSize.height),
         CGSize(width: resetX, height: panelSize.height)]
    }

    init(fontSize: CGFloat) {
        let regular = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let medium = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        func width(_ text: String, font: NSFont) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        percentWidth = ceil((0...100).map { width("\($0)%", font: medium) }.max() ?? 0) + 1
        let digitWidth = (0...9).map { width(String($0), font: regular) }.max() ?? 0
        resetWidth = ceil(8 * digitWidth + width("/ :", font: regular)) + 2
        dateWidth = ceil(4 * digitWidth + width("/", font: regular)) + 2
        panelSize = CGSize(width: 21 + percentWidth + 3 + resetWidth + 3,
                           height: max(28, ceil(regular.ascender - regular.descender + regular.leading) + 6))
    }
}
