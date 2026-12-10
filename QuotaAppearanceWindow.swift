import AppKit

final class QuotaAppearanceWindow: NSWindowController, NSWindowDelegate {
    typealias Save = (QuotaAppearance, @escaping (Result<Void, Error>) -> Void) -> Void

    private let colorRows: [(title: QuotaText, key: WritableKeyPath<QuotaAppearance, String>, sample: Int?)] = [
        (QuotaText("30% 及以上", "30% and up"), \.normalColor, 0),
        (QuotaText("11–29%", "11–29%"), \.warningColor, 1), (QuotaText("0–10%", "0–10%"), \.criticalColor, 2),
        (QuotaText("百分比", "Percentage"), \.percentTextColor, nil), (QuotaText("重置时间", "Reset time"), \.resetTextColor, nil)
    ]
    private let samplePercents = [68, 22, 8]
    private let original: QuotaAppearance
    private var draft: QuotaAppearance
    private let save: Save
    private var language: QuotaLanguage
    var onClose: (() -> Void)?
    private var saving = false

    private let preview = QuotaView(frame: .zero)
    private var previewWidth: NSLayoutConstraint!
    private var previewHeight: NSLayoutConstraint!
    private let samples = NSSegmentedControl(labels: ["68%", "22%", "8%"], trackingMode: .selectOne,
                                              target: nil, action: nil)
    private let fontSlider = NSSlider(value: 13, minValue: 8, maxValue: 20, target: nil, action: nil)
    private let fontValue = NSTextField(labelWithString: "")
    private var colorWells: [NSColorWell] = []
    private let restoreButton = NSButton()
    private let cancelButton = NSButton()
    private let saveButton = NSButton()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private var localizedLabels: [(NSTextField, QuotaText)] = []

    init(appearance: QuotaAppearance, language: QuotaLanguage, onSave: @escaping Save) {
        original = appearance
        draft = appearance
        save = onSave
        self.language = language
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 428, height: 310),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: panel)
        panel.delegate = self
        buildContent(in: panel.contentView!)
        updateLanguage(language)
        syncControls()
    }

    required init?(coder: NSCoder) { nil }

    func updateLanguage(_ value: QuotaLanguage) {
        language = value
        window?.title = value.text("编辑圆环样式", "Edit indicator appearance")
        samples.setAccessibilityLabel(value.text("预览额度", "Preview quota"))
        fontSlider.setAccessibilityLabel(value.text("字号", "Font size"))
        restoreButton.title = value.text("恢复默认", "Restore defaults")
        cancelButton.title = value.text("取消", "Cancel")
        saveButton.title = value.text("保存", "Save")
        errorLabel.stringValue = value.text("无法保存样式，请重试。", "Could not save the appearance. Try again.")
        for (field, text) in localizedLabels { field.stringValue = text.displayed(in: value) }
        for (index, row) in colorRows.enumerated() {
            let title = row.title.displayed(in: value)
            colorWells[index].setAccessibilityLabel(row.sample != nil ?
                value.text("圆环颜色，\(title)", "Ring color, \(title)") : value.text("\(title)颜色", "\(title) color"))
        }
        updatePreview()
    }

    func present(relativeTo anchor: NSWindow) {
        guard let window else { return }
        if !window.isVisible, let screen = anchor.screen ?? NSScreen.main {
            let bounds = screen.visibleFrame
            let size = window.frame.size
            let proposedY = anchor.frame.maxY + 10
            let y = proposedY + size.height <= bounds.maxY ? proposedY : anchor.frame.minY - size.height - 10
            window.setFrameOrigin(NSPoint(
                x: max(bounds.minX, min(anchor.frame.midX - size.width / 2, bounds.maxX - size.width)),
                y: max(bounds.minY, min(y, bounds.maxY - size.height))
            ))
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func buildContent(in content: NSView) {
        samples.target = self
        samples.action = #selector(updatePreview)
        samples.selectedSegment = 0
        preview.toolTip = nil
        previewWidth = preview.widthAnchor.constraint(equalToConstant: 0)
        previewHeight = preview.heightAnchor.constraint(equalToConstant: 0)
        let sampleRow = NSStackView(views: [preview, NSView(), samples])
        sampleRow.alignment = .centerY
        sampleRow.spacing = 8
        let previewBox = NSBox()
        previewBox.boxType = .custom
        previewBox.cornerRadius = 12
        previewBox.borderWidth = 0
        previewBox.fillColor = .controlBackgroundColor
        previewBox.contentView = sampleRow
        previewBox.contentViewMargins = NSSize(width: 14, height: 10)

        fontSlider.target = self
        fontSlider.action = #selector(changeFont)
        fontSlider.isContinuous = true
        fontValue.alignment = .right
        fontValue.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let fontRow = NSStackView(views: [localizedLabel(QuotaText("字号", "Font size")), fontSlider, fontValue])
        fontRow.alignment = .centerY
        fontRow.spacing = 10

        colorWells = colorRows.indices.map { index in
            let well = NSColorWell(frame: .zero)
            well.colorWellStyle = .minimal
            if #available(macOS 14, *) { well.supportsAlpha = false }
            well.tag = index
            well.target = self
            well.action = #selector(changeColor(_:))
            return well
        }
        let ringGroup = colorGroup(QuotaText("圆环颜色", "Ring colors"), rows: 0..<3)
        let textGroup = colorGroup(QuotaText("文字颜色", "Text colors"), rows: 3..<5)

        restoreButton.target = self
        restoreButton.action = #selector(restoreDefaults)
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        saveButton.target = self
        saveButton.action = #selector(commit)
        saveButton.keyEquivalent = "\r"
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        let footer = NSStackView(views: [restoreButton, NSView(), cancelButton, saveButton])
        footer.alignment = .centerY
        footer.spacing = 8

        let stack = NSStackView(views: [previewBox, fontRow, ringGroup, textGroup, footer, errorLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            previewBox.heightAnchor.constraint(equalToConstant: 62),
            fontValue.widthAnchor.constraint(equalToConstant: 52),
            previewWidth, previewHeight,
        ] + stack.views.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
    }

    private func localizedLabel(_ title: QuotaText) -> NSTextField {
        let field = NSTextField(labelWithString: title.displayed(in: language))
        localizedLabels.append((field, title))
        return field
    }

    private func colorGroup(_ title: QuotaText, rows: Range<Int>) -> NSStackView {
        let label = localizedLabel(title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let controls = NSStackView(views: rows.map { index in
            let item = NSStackView(views: [colorWells[index], localizedLabel(colorRows[index].title)])
            item.alignment = .centerY
            item.spacing = 6
            return item
        })
        controls.distribution = .fillEqually
        controls.spacing = 10
        let group = NSStackView(views: [label, controls])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 6
        controls.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        return group
    }

    private func syncControls() {
        fontSlider.doubleValue = draft.fontSize
        for (index, row) in colorRows.enumerated() {
            colorWells[index].color = swatchColor(draft[keyPath: row.key])
        }
        updatePreview()
    }

    private func swatchColor(_ value: String) -> NSColor {
        let color = QuotaAppearance.color(value) ?? .labelColor
        guard value == "secondaryLabel" else { return color }
        var opaqueColor = color
        preview.effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let resolved = color.usingColorSpace(.sRGB) else { return }
            opaqueColor = NSColor.windowBackgroundColor.blended(
                withFraction: resolved.alphaComponent, of: resolved.withAlphaComponent(1)) ?? color
        }
        return opaqueColor
    }

    @objc private func updatePreview() {
        let percent = samplePercents[samples.selectedSegment]
        preview.quotaAppearance = draft
        preview.entries = [QuotaDisplay(percentText: "\(percent)%", resetText: "12/31 18:30",
                                        detailText: "", titleText: language.text("样式预览", "Appearance preview"), remainingPercent: percent)]
        preview.setAccessibilityLabel(language.text("样式预览，\(percent)%", "Appearance preview, \(percent)%"))
        previewWidth.constant = preview.layout.panelSize.width
        previewHeight.constant = preview.layout.panelSize.height
        fontValue.stringValue = "\(Double(draft.fontSize).formatted(.number.precision(.fractionLength(0...2)))) pt"
        restoreButton.isEnabled = !saving && draft != .standard
        saveButton.isEnabled = !saving && draft != original
    }

    @objc private func changeFont() {
        draft.fontSize = (fontSlider.doubleValue * 2).rounded() / 2
        fontSlider.doubleValue = draft.fontSize
        updatePreview()
    }

    @objc private func changeColor(_ well: NSColorWell) {
        let row = colorRows[well.tag]
        guard let code = QuotaAppearance.colorCode(for: well.color) else {
            well.color = swatchColor(draft[keyPath: row.key])
            return
        }
        draft[keyPath: row.key] = code
        if let sample = row.sample { samples.selectedSegment = sample }
        updatePreview()
    }

    @objc private func restoreDefaults() {
        draft = .standard
        syncControls()
    }

    @objc private func cancel() {
        window?.performClose(nil)
    }

    @objc private func commit() {
        guard !saving, draft != original else { return }
        setSaving(true)
        errorLabel.isHidden = true
        save(draft) { [weak self] result in
            guard let self else { return }
            self.setSaving(false)
            switch result {
            case .success: self.window?.close()
            case .failure:
                self.errorLabel.isHidden = false
            }
        }
    }

    private func setSaving(_ active: Bool) {
        saving = active
        fontSlider.isEnabled = !active
        cancelButton.isEnabled = !active
        window?.standardWindowButton(.closeButton)?.isEnabled = !active
        for well in colorWells {
            if active { well.deactivate() }
            well.isEnabled = !active
        }
        updatePreview()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !saving }

    func windowWillClose(_ notification: Notification) {
        for well in colorWells where well.isActive { well.deactivate() }
        onClose?()
    }
}
