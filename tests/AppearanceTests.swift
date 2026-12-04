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
        let customBlue = try QuotaAppearance.decode(Data(#"{"normalColor": "systemBlue"}"#.utf8))
        precondition(customBlue.progressColor(remainingPercent: 30) == .systemBlue,
                     "An explicitly configured normal color must override the default")
        precondition(QuotaAppearanceLayout(fontSize: 20).panelSize.width > QuotaAppearanceLayout(fontSize: 13).panelSize.width)
        for fontSize in [CGFloat(8), 13, 20] {
            let layout = QuotaAppearanceLayout(fontSize: fontSize)
            let sizes = layout.fittingSizes
            precondition(sizes[0].width > sizes[1].width && sizes[1].width > sizes[2].width)
            precondition(sizes[2].width >= 21 + layout.percentWidth,
                         "The smallest bar must still fit the full remaining percentage")
            precondition(sizes[1].width - layout.resetX >= layout.dateWidth,
                         "The intermediate bar must fit a complete reset date")
            let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
            let dateWidth = ("12/31" as NSString).size(withAttributes: [.font: font]).width
            precondition(layout.dateWidth >= dateWidth, "The compact date must not truncate")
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
        print("Appearance tests passed")
    }
}
