import AppKit

struct QuotaAppearance: Encodable, Equatable {
    var fontSize: CGFloat = 13
    var normalColor = "#34C759"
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
        try standard.encoded().write(to: url, options: .withoutOverwriting)
    }

    @discardableResult
    func save(to url: URL) throws -> Data {
        let data = try encoded()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return data
    }

    private func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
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
        return Self.color(normalColor) ?? .systemGreen
    }

    func resetCreditColor(remainingDays: Int) -> NSColor {
        if remainingDays < 3 { return Self.color(criticalColor) ?? .systemRed }
        if remainingDays <= 7 { return Self.color(warningColor) ?? .systemOrange }
        return Self.color(normalColor) ?? .systemGreen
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

    static func colorCode(for color: NSColor) -> String? {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ component: CGFloat) -> Int {
            Int((min(1, max(0, component)) * 255).rounded())
        }
        return String(format: "#%02X%02X%02X", byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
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
    private let singleDigitWidth: CGFloat
    private let doubleDigitWidth: CGFloat
    let resetWidth: CGFloat
    let dateWidth: CGFloat
    let panelSize: CGSize
    let labeledWidth: CGFloat
    let dualWidth: CGFloat

    func percentageColumn(for percent: Int?) -> CGFloat {
        guard let percent else { return percentWidth }
        switch percent {
        case 0...9: return singleDigitWidth
        case 10...99: return doubleDigitWidth
        default: return percentWidth
        }
    }

    func fittingSizes(for percent: Int?) -> [CGSize] {
        let resetX = 21 + percentageColumn(for: percent) + 3
        return [resetWidth + 3, dateWidth + 3, 0].map {
            CGSize(width: resetX + $0, height: panelSize.height)
        }
    }

    func labeledDateWidth(dual: Bool) -> CGFloat {
        (dual ? dualWidth : labeledWidth) + dateWidth + 6
    }

    func labeledSizes(dual: Bool, compact: Bool, primaryHasDate: Bool) -> [CGSize] {
        let date = labeledDateWidth(dual: dual)
        var widths = compact ? [date] : [(dual ? dualWidth : labeledWidth) + resetWidth + 6, date]
        if dual {
            widths.append(labeledDateWidth(dual: false))
            if !primaryHasDate, !widths.contains(dualWidth) {
                widths.append(dualWidth)
                widths.sort(by: >)
            }
        }
        widths.append(labeledWidth)
        return widths.map { CGSize(width: $0, height: panelSize.height) }
    }

    init(fontSize: CGFloat, isChinese: Bool = true) {
        let regular = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let medium = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        func width(_ text: String, font: NSFont) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        let unknown = (isChinese ? QuotaLanguage.chinese : .english).shortUnknown
        // Reserve equal space within each digit count so a reading like 9% to 8% stays still.
        let single = (0...9).map { width("\($0)%", font: medium) }.max() ?? 0
        let double = (10...99).map { width("\($0)%", font: medium) }.max() ?? 0
        singleDigitWidth = ceil(single) + 3
        doubleDigitWidth = ceil(double) + 1
        percentWidth = ceil(max(single, double, width("100%", font: medium), width(unknown, font: medium))) + 1
        let digitWidth = (0...9).map { width(String($0), font: regular) }.max() ?? 0
        resetWidth = ceil(8 * digitWidth + width("/ :", font: regular)) + 2
        dateWidth = ceil(4 * digitWidth + width("/", font: regular)) + 2
        let weekWidth = width(isChinese ? "周 " : "Week ", font: medium)
        let periodWidth = max(width("5h ", font: medium), weekWidth, width(isChinese ? "999分钟 " : "999m ", font: medium))
        let amountWidth = max(percentWidth, width(isChinese ? "待刷新" : "Due", font: medium))
        labeledWidth = ceil(24 + periodWidth + amountWidth)
        let twoPeriods = 24 + width("5h   ", font: medium) + weekWidth + 2 * amountWidth
        dualWidth = max(labeledWidth + 8, ceil(twoPeriods))
        panelSize = CGSize(width: 21 + percentWidth + 3 + resetWidth + 3,
                           height: max(28, ceil(regular.ascender - regular.descender + regular.leading) + 6))
    }
}
