import AppKit

@main
struct AppearanceTests {
    static func main() throws {
        let custom = try QuotaAppearance.decode(Data(##"{"fontSize": 17, "criticalColor": "#FF0000"}"##.utf8))
        precondition(custom.fontSize == 17)
        precondition(custom.normalColor == "#34C759")
        let zero = custom.trackColor(remainingPercent: 0).usingColorSpace(.sRGB)!
        precondition(zero.redComponent == 1 && zero.greenComponent == 0 && zero.blueComponent == 0)
        precondition(QuotaAppearance.standard.trackColor(remainingPercent: 0) == .systemRed)
        precondition(custom.trackColor(remainingPercent: nil) != custom.trackColor(remainingPercent: 0))
        precondition(custom.progressColor(remainingPercent: 10) == custom.trackColor(remainingPercent: 0))
        precondition(custom.progressColor(remainingPercent: 11) == .systemOrange)
        precondition(custom.progressColor(remainingPercent: 29) == .systemOrange)
        precondition(custom.progressColor(remainingPercent: 30) == QuotaAppearance.color("#34C759"),
                     "30% must use the default green when no normal color was set")
        let standard = QuotaAppearance.standard
        for days in 0...2 {
            precondition(standard.resetCreditColor(remainingDays: days) == .systemRed)
        }
        for days in 3...7 {
            precondition(standard.resetCreditColor(remainingDays: days) == .systemOrange)
        }
        precondition(standard.resetCreditColor(remainingDays: 8) == QuotaAppearance.color("#34C759"))
        precondition(custom.resetCreditColor(remainingDays: 2) == QuotaAppearance.color("#FF0000"))
        let customBlue = try QuotaAppearance.decode(Data(#"{"normalColor": "systemBlue"}"#.utf8))
        precondition(customBlue.progressColor(remainingPercent: 30) == .systemBlue,
                     "An explicitly configured normal color must override the default")
        precondition(QuotaAppearanceLayout(fontSize: 20).panelSize.width > QuotaAppearanceLayout(fontSize: 13).panelSize.width)
        for fontSize in [CGFloat(8), 13, 20] {
            let layout = QuotaAppearanceLayout(fontSize: fontSize)
            let sizes = layout.fittingSizes(for: nil)
            precondition(sizes[0].width > sizes[1].width && sizes[1].width > sizes[2].width)
            precondition(sizes[2].width >= 21 + layout.percentWidth,
                         "The smallest bar must still fit the full remaining percentage")
            precondition(sizes[1].width - sizes[2].width >= layout.dateWidth,
                         "The intermediate bar must fit a complete reset date")
            let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
            let small = layout.fittingSizes(for: 1)
            let mediumSize = layout.fittingSizes(for: 10)
            precondition(small == layout.fittingSizes(for: 9) && mediumSize == layout.fittingSizes(for: 99))
            precondition(layout.fittingSizes(for: 100) == sizes)
            let mediumFont = NSFont.systemFont(ofSize: fontSize, weight: .medium)
            for (i, size) in sizes.enumerated() {
                precondition(small[i].width < mediumSize[i].width && mediumSize[i].width < size.width)
                precondition(small[i].width - small[2].width == size.width - sizes[2].width)
            }
            for percent in 0...100 {
                let glyphWidth = ("\(percent)%" as NSString).size(withAttributes: [.font: mediumFont]).width
                let gap = 3 + layout.percentageColumn(for: percent) - glyphWidth
                precondition((3...12).contains(gap), "Percent and date must have a readable gap at \(percent)%")
            }
            let dateWidth = ("12/31" as NSString).size(withAttributes: [.font: font]).width
            precondition(layout.dateWidth >= dateWidth, "The compact date must not truncate")
            let english = QuotaAppearanceLayout(fontSize: fontSize, isChinese: false)
            let medium = NSFont.systemFont(ofSize: fontSize, weight: .medium)
            for (label, availableWidth) in [("未知", layout.percentWidth), ("N/A", english.percentWidth)] {
                precondition(availableWidth >= (label as NSString).size(withAttributes: [.font: medium]).width)
            }
            for title in ["5h Due  Week 100%", "5h 100%  Week Due", "5h 100%  Week 100%", "5h N/A  Week 100%"] {
                let width = (title as NSString).size(withAttributes: [.font: medium]).width
                precondition(english.dualWidth - 24 >= width, "Both English periods must fit at a reset boundary")
            }
        }

        for invalid in [#"{"fontSize": 40}"#, ##"{"criticalColor": "#+12345"}"##, "{"] {
            precondition((try? QuotaAppearance.decode(Data(invalid.utf8))) == nil)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = directory.appendingPathComponent("appearance.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try QuotaAppearance.createDefaultFileIfNeeded(at: file)
        let initial = try QuotaAppearance.decode(Data(contentsOf: file))
        precondition(initial == .standard)
        try Data(#"{"fontSize": 17}"#.utf8).write(to: file)
        try QuotaAppearance.createDefaultFileIfNeeded(at: file)
        let edited = try QuotaAppearance.decode(Data(contentsOf: file))
        precondition(edited.fontSize == 17)
        var saved = edited
        saved.fontSize = 17.5
        saved.normalColor = QuotaAppearance.colorCode(for: NSColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1))!
        precondition(saved.normalColor == "#3366CC")
        precondition(saved.warningColor == "systemOrange" && saved.percentTextColor == "label")
        try saved.save(to: file)
        let reloaded = try QuotaAppearance.decode(Data(contentsOf: file))
        precondition(reloaded == saved)
        print("Appearance tests passed")
    }
}
