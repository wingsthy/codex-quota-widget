import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog
import ServiceManagement
import Darwin

private let targetBundleID = "com.openai.codex"
private let quotaPreview = CommandLine.arguments.contains("--preview") || (Bundle.main.bundleIdentifier?.hasSuffix(".preview") ?? false)

final class QuotaView: NSView {
    var entries: [QuotaDisplay] = [] { didSet { if entries != oldValue { needsDisplay = true } } }
    var fallbackText = "读取中…" { didSet { if fallbackText != oldValue { needsDisplay = true } } }
    var showsPeriods = false { didSet { if showsPeriods != oldValue { needsDisplay = true } } }
    var compactDates = false { didSet { if compactDates != oldValue { needsDisplay = true } } }
    var language = QuotaLanguage.chinese {
        didSet {
            guard language != oldValue else { return }
            if language.isChinese != oldValue.isChinese {
                layout = QuotaAppearanceLayout(fontSize: quotaAppearance.fontSize, isChinese: language.isChinese)
                needsDisplay = true
            }
            updateAccessibilityLabel()
        }
    }
    var cachedReading = false { didSet { if cachedReading != oldValue { needsDisplay = true } } }
    var quotaLabel = "Codex 额度圆环" {
        didSet { if quotaLabel != oldValue { updateAccessibilityLabel() } }
    }
    var refreshFeedback: QuotaRefreshFeedback? {
        didSet {
            guard refreshFeedback != oldValue else { return }
            needsDisplay = true
            updateAccessibilityLabel()
        }
    }
    var quotaAppearance = QuotaAppearance.standard {
        didSet {
            if quotaAppearance.fontSize != oldValue.fontSize {
                layout = QuotaAppearanceLayout(fontSize: quotaAppearance.fontSize, isChinese: language.isChinese)
            }
            if quotaAppearance != oldValue { needsDisplay = true }
        }
    }
    private(set) var layout = QuotaAppearanceLayout(fontSize: QuotaAppearance.standard.fontSize)
    var fittingSizes: [NSSize] {
        if showsPeriods {
            return layout.labeledSizes(dual: entries.count > 1, compact: compactDates,
                                       primaryHasDate: entries.first?.dateText != nil)
        }
        let sizes = layout.fittingSizes(for: entries.first?.remainingPercent)
        return compactDates ? Array(sizes.dropFirst()) : sizes
    }
    var onPositionChanged: ((NSPoint) -> Void)?
    weak var controller: QuotaController?
    private var leftPress: (gesture: QuotaClickTracker, windowOrigin: NSPoint, movable: Bool)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        updateAccessibilityLabel()
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let origin = window.convertPoint(toScreen: event.locationInWindow)
        leftPress = (QuotaClickTracker(origin: origin), window.frame.origin, controller?.isAutomaticallyAligned != true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var press = leftPress, let window else { return }
        let location = window.convertPoint(toScreen: event.locationInWindow)
        press.gesture.update(to: location)
        leftPress = press
        if press.gesture.dragged, press.movable, controller?.isAutomaticallyAligned != true {
            let origin = press.gesture.origin
            window.setFrameOrigin(NSPoint(x: press.windowOrigin.x + location.x - origin.x,
                                          y: press.windowOrigin.y + location.y - origin.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard var press = leftPress, let window else { return }
        leftPress = nil
        press.gesture.update(to: window.convertPoint(toScreen: event.locationInWindow))
        if press.gesture.dragged {
            if press.movable, window.frame.origin != press.windowOrigin { onPositionChanged?(window.frame.origin) }
        } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            controller?.toggleQuotaOverview(relativeTo: self)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let controller else { return false }
        controller.toggleQuotaOverview(relativeTo: self)
        return true
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let controller else { return }
        NSMenu.popUpContextMenu(shortcutMenu(for: controller), with: event, for: self)
    }

    fileprivate func shortcutMenu(for controller: QuotaController, showsComposer: Bool = true) -> NSMenu {
        let menu = NSMenu()
        let refreshTitle = refreshFeedback == .cooldown ? language.text("请稍后刷新", "Try Again Shortly") : language.text("立即刷新", "Refresh Now")
        let refresh = NSMenuItem(title: refreshTitle, action: #selector(QuotaController.refreshNow), keyEquivalent: "")
        refresh.target = controller
        menu.addItem(refresh)
        let setup = NSMenuItem(title: language.text("显示状态", "Show Status"), action: #selector(QuotaController.showSetup), keyEquivalent: "")
        setup.target = controller
        menu.addItem(setup)
        let edit = NSMenuItem(title: language.text("编辑样式", "Edit Style"), action: #selector(QuotaController.openAppearanceEditor), keyEquivalent: "")
        edit.target = controller
        menu.addItem(edit)
        let settings = NSMenuItem(title: language.text("设置", "Setting"), action: #selector(QuotaController.openPreferences), keyEquivalent: "")
        settings.target = controller
        menu.addItem(settings)
        if showsComposer && !controller.automaticPlacementEnabled {
            let enable = NSMenuItem(title: language.text("打开辅助功能设置…", "Open Accessibility Settings…"), action: #selector(QuotaController.openAccessibilitySettings), keyEquivalent: "")
            enable.target = controller
            menu.addItem(enable)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: language.text("退出额度圆环", "Quit Quota Indicator"), action: #selector(QuotaController.quit), keyEquivalent: "")
        quit.target = controller
        menu.addItem(quit)
        return menu
    }

    private func updateAccessibilityLabel() {
        setAccessibilityLabel(refreshFeedback.map { $0.title(in: language) + language.text("，", ", ") + quotaLabel } ?? quotaLabel)
    }

    private func drawText(_ text: String, in rect: NSRect, weight: NSFont.Weight, color: NSColor,
                          fontSize: CGFloat? = nil) {
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize ?? quotaAppearance.fontSize, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: style,
        ])
        let height = ceil(label.size().height)
        label.draw(in: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height))
    }

    override func draw(_ dirtyRect: NSRect) {
        let drawStart = ProcessInfo.processInfo.systemUptime
        let drawCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer { controller?.recordDraw(startedAt: drawStart, cpuStart: drawCPU) }
        super.draw(dirtyRect)
        // Replace old pixels before painting the translucent pill; source-over
        // alone leaves prior glyphs and accumulates alpha across redraws.
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        let pill = bounds.insetBy(dx: 1, dy: 2)
        NSColor.windowBackgroundColor.withAlphaComponent(0.94).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        let item = entries.first
        let ring = NSRect(x: 6, y: bounds.midY - 6, width: 12, height: 12)
        QuotaRing.draw(item?.remainingPercent, in: ring,
                       trackColor: quotaAppearance.trackColor(remainingPercent: item?.remainingPercent),
                       progressColor: quotaAppearance.progressColor(remainingPercent:))
        if refreshFeedback != nil || cachedReading {
            let feedback = refreshFeedback
            let configuration = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
                .applying(.init(paletteColors: [feedback?.tint ?? .secondaryLabelColor]))
            NSImage(systemSymbolName: feedback?.symbol ?? "clock", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)?.draw(in: ring.insetBy(dx: 2, dy: 2))
        }
        guard let item = item else {
            drawText(fallbackText, in: NSRect(x: 22, y: 0, width: bounds.width - 28, height: bounds.height), weight: .regular, color: .secondaryLabelColor)
            return
        }
        if showsPeriods {
            drawPeriods(item)
            return
        }
        if item.percentText.isEmpty {
            let width = bounds.width - 24
            let label = width >= layout.resetWidth ? item.resetText : (item.compactResetText ?? item.resetText)
            let fontSize = min(quotaAppearance.fontSize, width / CGFloat(max(1, label.count)))
            drawText(label, in: NSRect(x: 21, y: 0, width: width, height: bounds.height),
                     weight: .regular, color: .secondaryLabelColor, fontSize: fontSize)
            return
        }
        let percentWidth = layout.percentageColumn(for: item.remainingPercent)
        drawText(item.percentText, in: NSRect(x: 21, y: 0, width: percentWidth, height: bounds.height),
                 weight: .medium, color: QuotaAppearance.color(quotaAppearance.percentTextColor) ?? .labelColor)
        let resetX = 21 + percentWidth + 3
        let resetWidth = bounds.width - resetX - 3
        if resetWidth >= layout.dateWidth {
            let reset = !compactDates && resetWidth >= layout.resetWidth ? item.resetText :
                item.dateText ?? String(item.resetText.split(separator: " ").first ?? Substring(item.resetText))
            drawText(reset, in: NSRect(x: resetX, y: 0, width: resetWidth, height: bounds.height),
                     weight: .regular, color: QuotaAppearance.color(quotaAppearance.resetTextColor) ?? .secondaryLabelColor)
        }
    }

    private func drawPeriods(_ primary: QuotaDisplay) {
        let minimumDualWidth = primary.dateText == nil ? layout.dualWidth : layout.labeledDateWidth(dual: true)
        let hasRoomForTwo = entries.count > 1 && bounds.width >= minimumDualWidth
        let width = (hasRoomForTwo ? layout.dualWidth : layout.labeledWidth) - 24
        let text = hasRoomForTwo ? primary.labeledPercent + "  " + entries[1].labeledPercent : primary.labeledPercent
        let color = QuotaAppearance.color(quotaAppearance.percentTextColor) ?? .labelColor
        drawText(text, in: NSRect(x: 21, y: 0, width: max(0, min(width, bounds.width - 24)), height: bounds.height),
                 weight: .medium, color: color)
        let dateX = width + 24
        let remaining = bounds.width - dateX - 4
        guard remaining >= layout.dateWidth, let day = primary.dateText else { return }
        let date = !compactDates && remaining >= layout.resetWidth ? primary.resetText : day
        drawText(date, in: NSRect(x: dateX, y: 0, width: remaining, height: bounds.height),
                 weight: .regular, color: QuotaAppearance.color(quotaAppearance.resetTextColor) ?? .secondaryLabelColor)
    }
}

final class QuotaController: NSObject, NSApplicationDelegate {
    private enum PlacementStatus: String {
        case waitingForPermission, windowUnavailable, indicatorUnavailable, mainIndicatorUnavailable, obstructed, aligned
    }

    private var panel: NSPanel!
    private var primaryScreenMaxY: CGFloat?
    private var alignedDisplayFrames: [CGRect] = []
    private var view: QuotaView!
    private var quotaReading = QuotaReading()
    private var displayCache = QuotaDisplayCache()
    private var periodSelection = QuotaPeriodSelection()
    private var preferences = QuotaPreferences()
    private var preferencesWindow: QuotaPreferencesWindow?
    private var diagnosticsWindow: QuotaDiagnosticsWindow?
    private let updates = QuotaUpdates()
    private let preferencesQueue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.preferences", qos: .utility)
    private var loginStartup: Bool?
    private var setupWindow: QuotaSetupWindow?
    private let overviewPresentation = QuotaSetupPresentation()
    private var overviewPopover: QuotaOverviewPopover?
    private var displayMode = QuotaDisplayMode.load(from: .standard)
    private var displayPause = QuotaDisplayPause.load(from: .standard)
    private var pauseTimer: Timer?
    private var composerTrackingEnabled: Bool { displayMode.showsComposer && displayPause == .none }
    private var statusItem: NSStatusItem?
    private var statusItemSpokenReading: String?
    private var menuWarning = MenuBarQuotaWarning()
    private var manualRelocation = QuotaManualRelocation()
    private struct RelocationVisibility {
        let request: UUID
        let pid: pid_t
        let generation: Int
        let frame: NSRect
        let anchorSampledAt: TimeInterval?
    }
    private var pendingRelocationVisibility: RelocationVisibility?
    private var suppressPlacementQuotaHints = false
    private var repairingSource = false
    private lazy var installedForSourceRepair = QuotaDistribution.current == .direct || PythonRuntime.isInstalled(QuotaAppLocation.current)
    private var sourceRepairMessage: String?
    private var installLaunch = QuotaLaunchStatus.token(in: CommandLine.arguments)
    private lazy var launchStatusPublisher: QuotaLaunchStatusPublisher = {
        let support = QuotaAppearance.url.deletingLastPathComponent()
        return QuotaLaunchStatusPublisher(write: { try $0.write(in: support) }, onWriteFailure: {
            DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "startup").error("无法写入启动确认")
        })
    }()
    private var requestedLaunchStatus: QuotaLaunchStatus?
    private var launchReportingUntil: TimeInterval = 0
    private var setupCodexIsActive = false
    private var refreshFeedback: QuotaRefreshFeedback?
    private var showRefreshOnPill = false
    private var dismissRefreshFeedback: DispatchWorkItem?
    private var lastRefresh = Date.distantPast
    private let quotaAlerts = QuotaUsageNotifications()
    private let quotaHistory = QuotaHistoryStore()
    private var quotaAlertSalt: String?
    private var quotaHistorySalt: String?
    private lazy var quotaFeed = QuotaFeed { [weak self] value in
        guard let self else { return }
        if case .retryDelay = value {
            self.quotaReading.update(value, uptime: ProcessInfo.processInfo.systemUptime)
            self.updateSetup()
            return
        }
        if !self.preview { self.quotaHistory.maintain(at: Date().timeIntervalSince1970) }
        if case .accountChanged = value {
            self.periodSelection.reset()
            self.menuWarning = MenuBarQuotaWarning()
            self.overviewPresentation.clearCreditDetails()
        }
        if case .failure(false, _, _) = value { self.overviewPresentation.clearCreditDetails() }
        if case .restored = value { self.overviewPresentation.clearCreditDetails() }
        if case .snapshot(let snapshot) = value {
            self.overviewPresentation.observeCreditSnapshot(snapshot)
            self.sourceRepairMessage = nil
            self.overviewPresentation.showSourceRepair(nil, busy: false)
            self.overviewPresentation.retainTrends(for: snapshot, now: Date())
        } else if !self.preview {
            self.overviewPresentation.showTrends([:])
            if self.preferences.alerts.enabled { self.quotaAlerts.invalidateObservation() }
            if self.preferences.historyEnabled { self.quotaHistory.invalidateObservation() }
        }
        self.lastRefresh = Date()
        self.quotaReading.update(value, uptime: ProcessInfo.processInfo.systemUptime)
        if case .snapshot = value { self.prefetchCreditsIfNeeded() }
        self.render()
        self.scheduleQuotaPresentationChange()
        self.publishLaunchStatus()
    }
    private var timer: Timer?
    private var quotaPresentationTimer: Timer?
    private var positionTimer: Timer?
    private var appearanceTimer: Timer?
    private var backgroundVisibility: BackgroundQuotaVisibility?
    private var appearanceData: Data?
    private let appearanceQueue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.appearance", qos: .utility)
    private var appearanceReadInFlight = false
    private let appearanceLog = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "appearance")
    private var appearanceWindow: QuotaAppearanceWindow?
    private let placementQueue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.placement", qos: .userInitiated)
    // Written and read only on placementQueue. Reuse the already resolved
    // WindowServer identity, never its coordinates, for resize invalidation.
    private var lookupWindowNumber: Int?
    private lazy var composerLocator = ComposerLocator { [weak self] pid, frame in
        let windows = BackgroundVisibilityPolicy.readWindows(ownedBy: pid)
        let host = BackgroundVisibilityPolicy.foregroundWindow(pid: pid, ax: frame, windows: windows)
        self?.lookupWindowNumber = host.flatMap { bounds in
            let matches = windows?.filter { $0.layer == 0 && $0.alpha > 0 && BackgroundVisibilityPolicy.sameFrame($0.bounds, bounds) }
            return matches?.count == 1 ? matches?.first?.number : nil
        }
        return host
    }
    private var displayedHost: (pid: pid_t, number: Int, generation: Int)?
    private var resizeProbeInFlight = false
    private var nextResizeProbe: TimeInterval = 0
    private var placementRevision: UInt = 0

    // Main thread. No polling or AX calls. A late answer may never hide a
    // replacement panel, move it, show it, or grant a background lease.
    private func checkChangedHost(at now: TimeInterval) {
        guard let host = displayedHost, host.generation == windowGeneration,
              observingPID == host.pid, isAutomaticallyAligned, panel.isVisible,
              !resizeProbeInFlight, now >= nextResizeProbe, let top = primaryScreenMaxY,
              let number = CGWindowID(exactly: host.number) else { return }
        let frame = panel.frame
        let region = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
        let revision = placementRevision
        resizeProbeInFlight = true
        nextResizeProbe = now + 0.032
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let windows = BackgroundVisibilityPolicy.readWindows(ownedBy: host.pid, number: number)
            let outside = BackgroundVisibilityPolicy.outsideLiveWindow(pid: host.pid, number: host.number,
                                                                       region: region, windows: windows)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.resizeProbeInFlight = false
                guard outside, self.placementRevision == revision, self.windowGeneration == host.generation,
                      self.observingPID == host.pid, self.isAutomaticallyAligned, self.panel.isVisible,
                      self.panel.frame == frame else { return }
                self.panel.orderOut(nil)
                self.logPresentation()
            }
        }
    }
    private var observingPID: pid_t?
    private lazy var composerEvents = ComposerEvents(queue: placementQueue, onActivated: { [weak self] pid in
        guard let self, self.observingPID == pid, !self.isAutomaticallyAligned else { return }
        self.requestPlacement()
    }) { [weak self] name, at, element in
        guard let self else { return }
        // One fresh foreground check for this synchronous callback; later
        // lookup and result application still independently revalidate.
        self.requestPlacement(beforeSchedule: {
            self.suppressPlacementQuotaHints = false
            self.placementSignals.record(name, at: at)
            switch name {
            case kAXMovedNotification, kAXResizedNotification: self.checkChangedHost(at: at)
            case kAXMenuOpenedNotification: self.openMenus.opened(element)
            case kAXMenuClosedNotification: self.openMenus.closed(element)
            case kAXMainWindowChangedNotification, kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification,
                 kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
                if name == kAXMainWindowChangedNotification || name == kAXWindowMiniaturizedNotification {
                    self.openMenus.reset()
                }
                self.windowGeneration &+= 1
                self.horizontalTracking.cancel()
                self.requireApplicationWindow = true
            default: break
            }
        }, invalidatesBackground: true)
    }
    private var placementSignals = ComposerEventBatch()
    private var openMenus = ComposerMenuState()
    private var requireApplicationWindow = true
    private var windowGeneration = 0
    private let placementLog = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "placement")
    private struct MainStep {
        let name: String
        let wall: Double
        let cpu: Double
    }
    private var mainSteps: [MainStep]?
    private let mainActivity = MainActivityDiagnostics()
    private var foregroundIdentity = ForegroundIdentityCache<NSRunningApplication>(targetBundleID: targetBundleID)
    private var nextIdentityReport: TimeInterval = 0

    private func measureMainStep<T>(_ name: String, _ body: () -> T) -> T {
        guard mainSteps != nil else { return mainActivity.measure("step.\(name)", body) }
        let started = ProcessInfo.processInfo.systemUptime
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer { recordMainStep(name, startedAt: started, cpuStart: cpu) }
        return mainActivity.measure("step.\(name)", body)
    }

    private func recordMainStep(_ name: String, startedAt: TimeInterval, cpuStart: UInt64) {
        let wall = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let cpu = cpuStart > 0 && cpuEnd >= cpuStart ? Double(cpuEnd - cpuStart) / 1_000_000 : -1
        if let count = mainSteps?.count, count < 32 {
            mainSteps?.append(MainStep(name: name, wall: wall, cpu: cpu))
        } else if name == "view.draw", wall >= 16 {
            placementLog.notice("Overlay draw slow: wall_ms=\(Int(wall)) cpu_ms=\(cpu)")
        }
    }

    func recordDraw(startedAt: TimeInterval, cpuStart: UInt64) {
        recordMainStep("view.draw", startedAt: startedAt, cpuStart: cpuStart)
    }
    private var placementStatus: PlacementStatus?
    private var placementInFlight = false
    private var placementRequests = PlacementRequestBatch()
    private var placementWork: PrecisePlacementTimer?
    private struct PlacementSchedule {
        let created: TimeInterval
        let due: TimeInterval
        let fired: TimeInterval
    }
    private var placementRetry: PlacementScheduledTask?
    private var horizontalTracking = HorizontalTrackingWindow()
    private var quietPositionChecks = 0
    private var recoverySchedule = PlacementRecoverySchedule()
    private var lastPresentation = ""
    private var placementGap = PlacementGapMonitor()
    private let recoveryCapture = PlacementRecoveryCapture(deadline: DiagnosticConfiguration.current.placementRecoveryDeadline)
    private var recoveryTraceSession: PlacementRecoveryCapture.Session?
    private var recoveryTraceStart: TimeInterval?
    private var recoveryTraceEpisode = 0
    private var recoveryTraceRound = 0
    private var recoveryTracePending: Int?
    private let preview = quotaPreview
    private let positionXKey = "overlayPositionX"
    private let positionYKey = "overlayPositionY"
    private let anchorRightKey = "composerAnchorRight"
    private let anchorBottomKey = "composerAnchorBottom"

    var automaticPlacementEnabled: Bool { !preview && composerTrackingEnabled && AXIsProcessTrusted() }
    var isAutomaticallyAligned: Bool { placementStatus == .aligned }
    private var confirmedComposerVisible: Bool {
        isAutomaticallyAligned &&
            (setupCodexIsActive || backgroundVisibility?.hasVerifiedAnchor == true) &&
            panel.isVisible && panel.occlusionState.contains(.visible)
    }

    @objc func requestPlacementPermission() {
        guard !preview, composerTrackingEnabled || overviewPresentation.awaitingComposerAccess else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func completeComposerRequest() {
        guard !preview, displayMode == .menuBar, displayPause == .none,
              overviewPresentation.completeComposerRequestIfReady(AXIsProcessTrusted) else { return }
        changeDisplayMode(.both)
    }

    @objc func openAppearanceEditor() {
        overviewPopover?.close()
        if appearanceWindow == nil {
            appearanceWindow = QuotaAppearanceWindow(appearance: view.quotaAppearance, language: preferences.language) { [weak self] appearance, completion in
                guard let self else { return }
                self.appearanceQueue.async {
                    let result = Result { try appearance.save(to: QuotaAppearance.url) }
                    DispatchQueue.main.async {
                        switch result {
                        case .success(let data): self.applyAppearanceData(data)
                        case .failure: self.appearanceLog.error("Could not save appearance configuration")
                        }
                        completion(result.map { _ in () })
                    }
                }
            }
            appearanceWindow?.onClose = { [weak self] in self?.appearanceWindow = nil }
        }
        appearanceWindow?.present(relativeTo: panel)
    }

    @objc func openPreferences() { showPreferences(openQuota: false) }

    private func showPreferences(openQuota: Bool) {
        overviewPopover?.close()
        if preferencesWindow == nil {
            let settings = QuotaPreferencesWindow(preferences: preferences, mode: displayMode, updates: updates, save: { [weak self] in
                self?.updatePreferences($0)
            }, changeMode: { [weak self] in
                self?.changeDisplayMode($0)
            }, changeStartup: { [weak self] in
                self?.updateLoginStartup($0)
            }, appearance: { [weak self] in
                self?.openAppearanceEditor()
            }, status: { [weak self] in
                self?.showSetup()
            }, pause: { [weak self] in self?.setDisplayPause($0) }, diagnostics: { [weak self] in
                self?.openDiagnostics()
            }, clearHistory: { [weak self] in
                guard let self, !self.preview else { return }
                self.overviewPresentation.showTrends([:])
                self.quotaHistory.clear()
            })
            settings.onClose = { [weak self] in self?.preferencesWindow = nil }
            preferencesWindow = settings
            settings.showPause(displayPause)
            if !preview {
                settings.showAlerts(quotaAlerts.status)
                settings.showHistory(quotaHistory.status)
                quotaAlerts.updatePermission()
            }
            settings.window?.center()
            updateLoginStartup(nil)
        }
        if openQuota { preferencesWindow?.showQuotaSettings() }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        preferencesWindow?.window?.makeKeyAndOrderFront(nil)
    }

    private func openDiagnostics() {
        if diagnosticsWindow == nil {
            diagnosticsWindow = QuotaDiagnosticsWindow(language: preferences.language, capture: recoveryCapture)
            diagnosticsWindow?.window?.center()
        }
        diagnosticsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    private func updatePreferences(_ requested: QuotaPreferences) {
        var updated = requested
        guard updated != preferences else { return }
        let previousSizes = view.fittingSizes
        let changeUpdateFrequency = updated.updateFrequency != preferences.updateFrequency
        let changeAlerts = updated.alerts != preferences.alerts
        let enableAlerts = updated.alerts.enabled && !preferences.alerts.enabled
        let changeHistory = updated.historyEnabled != preferences.historyEnabled
        if enableAlerts { updated.alertActivation = Date() }
        if preferences.policy != updated.policy { periodSelection.reset() }
        if preferences.language != updated.language {
            appearanceWindow?.updateLanguage(updated.language)
            diagnosticsWindow?.updateLanguage(updated.language)
        }
        preferences = updated
        preferences.save()
        view.showsPeriods = updated.policy.needsPeriodLabel
        view.compactDates = updated.compactDates
        view.language = updated.language
        preferencesWindow?.update(preferences: updated, mode: displayMode)
        if changeUpdateFrequency && !preview { updates.setFrequency(updated.updateFrequency) }
        if changeAlerts && !preview {
            quotaAlerts.configure(updated.alerts, activatedAt: updated.alertActivation, requestPermission: enableAlerts)
        }
        if changeHistory && !preview {
            overviewPresentation.showTrends([:])
            quotaHistory.configure(enabled: updated.historyEnabled)
        }
        render()
        if view.fittingSizes != previousSizes { refreshPresentationLayout() }
    }

    private func updateLoginStartup(_ enabled: Bool?) {
        let settings = preferencesWindow
        settings?.showLoginStartup(loginStartup, busy: enabled != nil)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let app = QuotaAppLocation.current
        preferencesQueue.async { [weak self, weak settings] in
            let result = Result {
                if QuotaDistribution.current == .direct {
                    let service = SMAppService.mainApp
                    if let enabled {
                        if enabled { try service.register() } else { try service.unregister() }
                    }
                    let status = service.status
                    return (status == .enabled || status == .requiresApproval, status == .requiresApproval)
                }
                if let enabled { try QuotaLoginStartup.set(enabled, home: home, app: app) }
                return (try QuotaLoginStartup.read(home: home, app: app), false)
            }
            DispatchQueue.main.async {
                guard let self, let settings, self.preferencesWindow === settings else { return }
                switch result {
                case .success(let value):
                    self.loginStartup = value.0
                    settings.showLoginStartup(value.0, needsApproval: value.1)
                case .failure:
                    settings.showLoginStartup(self.loginStartup, error: enabled != nil)
                }
            }
        }
    }

    private func prepareAppearanceFile() {
        do {
            try QuotaAppearance.createDefaultFileIfNeeded(at: QuotaAppearance.url)
        } catch {
            appearanceLog.error("Could not create appearance configuration")
        }
    }

    private func reloadAppearance() {
        mainActivity.measure("callback.appearance") { reloadAppearanceContents() }
    }

    private func reloadAppearanceContents() {
        applyAppearanceData(try? Data(contentsOf: QuotaAppearance.url))
    }

    private func requestAppearanceReload() {
        // Periodic disk I/O must not delay a validated placement result.
        // Startup still loads inline before the first placement.
        guard !appearanceReadInFlight else { return }
        appearanceReadInFlight = true
        let url = QuotaAppearance.url
        appearanceQueue.async { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            let data = try? Data(contentsOf: url)
            let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
            if elapsed >= 16 {
                self?.appearanceLog.notice("Appearance background read: wall_ms=\(elapsed) available=\(data != nil)")
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.appearanceReadInFlight = false
                self.mainActivity.measure("callback.appearance-apply") { self.applyAppearanceData(data) }
            }
        }
    }

    private func applyAppearanceData(_ value: Data?) {
        guard let data = value, data != appearanceData else { return }
        appearanceData = data
        do {
            let appearance = try QuotaAppearance.decode(data)
            guard view.quotaAppearance != appearance else { return }
            let oldFrame = panel.frame
            view.quotaAppearance = appearance
            let size = view.fittingSizes.first ?? view.layout.panelSize
            panel.setFrame(NSRect(x: oldFrame.maxX - size.width, y: oldFrame.midY - size.height / 2,
                                  width: size.width, height: size.height), display: true)
            appearanceLog.notice("Appearance updated, font size: \(Double(appearance.fontSize))")
            requestPlacement()
        } catch {
            appearanceLog.error("Invalid appearance configuration; keeping the previous style")
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let frame = NSRect(origin: .zero, size: QuotaAppearanceLayout(fontSize: QuotaAppearance.standard.fontSize).panelSize)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        mainActivity.start()
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovable = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        backgroundVisibility = BackgroundQuotaVisibility(panel: panel) { [weak self] in
            self?.updateSetup()
            self?.publishLaunchStatus()
        }
        view = QuotaView(frame: frame)
        view.controller = self
        view.compactDates = preferences.compactDates
        view.language = preferences.language
        view.showsPeriods = preferences.policy.needsPeriodLabel
        view.onPositionChanged = { [weak self] point in self?.savePosition(point) }
        panel.contentView = view
        NotificationCenter.default.addObserver(self, selector: #selector(panelVisibilityChanged),
            name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(quotaClockChanged),
            name: .NSSystemClockDidChange, object: nil)
        let hasAppearance = FileManager.default.fileExists(atPath: QuotaAppearance.url.path)
        prepareAppearanceFile()
        reloadAppearance()
        panel.setFrameOrigin(initialPosition())
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged), name: NSWorkspace.didWakeNotification, object: nil)
        if QuotaDistribution.current == .direct && !preview {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(desktopLaunched(_:)),
                                                              name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(backgroundSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        let appearanceTracking = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.requestAppearanceReload() }
        appearanceTracking.tolerance = 0.3
        appearanceTimer = appearanceTracking
        updateStatusItem()
        startComposerTracking()
        schedulePauseEnd()
        if composerTrackingEnabled && !preview {
            placementLog.notice("Accessibility authorization at launch: \(self.automaticPlacementEnabled)")
        }
        if !preview {
            quotaAlerts.onStatus = { [weak self] status in self?.preferencesWindow?.showAlerts(status) }
            quotaHistory.onStatus = { [weak self] status in self?.preferencesWindow?.showHistory(status) }
            quotaAlerts.onIdentitySalt = { [weak self] salt in
                guard let self else { return }
                self.quotaAlertSalt = salt
                self.quotaFeed.setUsageSalt(self.quotaHistorySalt ?? salt)
            }
            quotaHistory.onIdentitySalt = { [weak self] salt in
                guard let self else { return }
                self.quotaHistorySalt = salt
                self.quotaFeed.setUsageSalt(salt ?? self.quotaAlertSalt)
            }
            quotaHistory.onTrends = { [weak self] requestID, trends in
                guard let self, self.preferences.historyEnabled,
                      let snapshot = self.quotaReading.snapshot, snapshot.usage_request_id == requestID,
                      let account = snapshot.verifiedUsageAccount else { return }
                self.overviewPresentation.showTrends(trends, account: account)
            }
            quotaFeed.onUsageIdentity = { [weak self] requestID, account in
                guard let self, let snapshot = self.quotaReading.snapshot,
                      snapshot.usage_request_id == requestID, snapshot.verifiedUsageAccount == account else { return }
                let now = Date().timeIntervalSince1970
                self.quotaAlerts.accept(snapshot: snapshot, account: account, language: self.preferences.language, now: now)
                self.quotaHistory.accept(snapshot: snapshot, account: account, now: now)
            }
            quotaAlerts.configure(preferences.alerts, activatedAt: preferences.alertActivation)
            quotaHistory.configure(enabled: preferences.historyEnabled)
            quotaHistory.maintain(at: Date().timeIntervalSince1970)
            updates.onReadyChange = { [weak self] version, installing in
                self?.overviewPresentation.readyUpdate = version
                self?.overviewPresentation.installingUpdate = installing
            }
            updates.onInstallFailure = { [weak self] in
                self?.openPreferences()
                self?.preferencesWindow?.showUpdateDetails()
            }
            updates.setFrequency(preferences.updateFrequency)
        }
        quotaFeed.start(active: targetIsFrontmost())
        foregroundChanged()
        DispatchQueue.main.async { [weak self] in
            self?.launchReportingUntil = ProcessInfo.processInfo.systemUptime + 10
            self?.publishLaunchStatus()
        }
        if !preview { QuotaImageLauncher.record(.ready) }
        presentStartupWindow(hasAppearance: hasAppearance)
    }

    private func presentStartupWindow(hasAppearance: Bool) {
        var firstInstall = false
        if !preview, QuotaDistribution.current == .direct,
           let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let installer = QuotaImageInstall(home: FileManager.default.homeDirectoryForCurrentUser,
                                              sharedApplications: URL(fileURLWithPath: "/Applications"))
            if let token = installer.firstLaunchToken(at: QuotaAppLocation.current, version: version),
               installLaunch == nil || installLaunch == token {
                installLaunch = token
                firstInstall = displayMode == .menuBar
                installer.clearFirstLaunch(token)
            }
        }
        let automaticLaunch = QuotaOverlayApp.automaticLaunch
        if QuotaSetupInvitation.needsFirstWindow(distribution: .current, mode: displayMode,
                                               hasAppearance: hasAppearance,
                                               automated: preview || automaticLaunch || installLaunch != nil) {
            firstInstall = true
        }
        switch QuotaSetupInvitation.presentation(arguments: CommandLine.arguments, defaults: .standard,
                                                  preview: preview, automaticLaunch: automaticLaunch,
                                                  imageHandoff: CommandLine.arguments.contains(QuotaImageLauncher.handoff),
                                                  firstInstall: firstInstall) {
        case .silent: break
        case .firstRun: presentSetup(firstRun: true)
        case .status: presentInstalledApp(statusRequested: CommandLine.arguments.contains("--show-setup"))
        }
    }

    private func presentInstalledApp(statusRequested: Bool) {
        if QuotaSetupInvitation.useMenuOverview(distribution: .current, mode: displayMode,
                                               statusRequested: statusRequested || setupWindow != nil) {
            DispatchQueue.main.async { [weak self] in self?.presentStartupOverview() }
        } else {
            showSetup()
        }
    }

    // The system may attach the menu button after the app launch callback.
    // A hidden or missing menu bar must not leave a first-time user with no UI.
    private func presentStartupOverview(retries: Int = 3) {
        guard setupWindow == nil, overviewPopover?.isShown != true else { return }
        if let button = statusItem?.button, let window = button.window, window.isVisible,
           QuotaSetupInvitation.usableMenuAnchor(window.convertToScreen(button.convert(button.bounds, to: nil)),
                                                  on: NSScreen.screens.map(\.frame)) {
            toggleQuotaOverview(relativeTo: button)
            if overviewPopover?.isShown == true { return }
        }
        guard retries > 0 else { showSetup(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.presentStartupOverview(retries: retries - 1)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // An explicit Finder reopen needs a window that remains visible
        // after the system confirmation sheet or Settings loses focus.
        if !preview { QuotaImageLauncher.record(.reopened) }
        presentInstalledApp(statusRequested: true)
        return false
    }

    @objc func showSetup() {
        presentSetup(firstRun: false)
    }

    private func presentSetup(firstRun: Bool) {
        guard !preview else { return }
        overviewPopover?.close()
        if setupWindow == nil {
            let setup = QuotaSetupWindow(presentation: overviewPresentation, firstRun: firstRun) { [weak self] in
                self?.performOverviewAction($0)
            }
            setup.onClose = { [weak self] in
                self?.overviewPresentation.collapseCreditDetails()
                self?.setupWindow = nil
            }
            setupWindow = setup
        }
        updateSetup(showing: true)
        setupWindow?.showWindow(nil)
        if setupWindow?.window?.isVisible == true { QuotaImageLauncher.record(.statusWindow) }
    }

    private func performOverviewAction(_ action: QuotaSetupAction) {
        switch action {
        case .enableComposer:
            guard !preview, displayMode == .menuBar, displayPause == .none else { return }
            switch overviewPresentation.requestComposer(AXIsProcessTrusted) {
            case .enable: changeDisplayMode(.both)
            case .prompt: requestPlacementPermission()
            case .settings: openAccessibilitySettings()
            case .ignore: break
            }
        case .cancelComposer:
            overviewPresentation.cancelComposerRequest()
        case .prepareCreditDetails: overviewPresentation.prepareCreditDetails(load: loadCreditDetails)
        case .toggleCreditDetails: overviewPresentation.toggleCreditDetails(load: loadCreditDetails)
        case .refresh: startManualRefresh(showOnPill: false)
        case .installUpdate: updates.installNow()
        case .authorize: requestPlacementPermission()
        case .openAccessibilitySettings: openAccessibilitySettings()
        case .openCodex: openCodexForSetup()
        case .preferences: openPreferences()
        case .quotaSettings: showPreferences(openQuota: true)
        case .diagnostics: openDiagnostics()
        case .repairSource:
            if overviewPopover?.isShown == true { showSetup() }
            chooseQuotaSource()
        case .relocate: relocateComposer()
        case .showStatus: showSetup()
        case .displayMode(let mode): changeDisplayMode(mode)
        case .resume: setDisplayPause(.none)
        }
    }

    // Trigger only on a successful reading or activation, never from layout or animation.
    private func prefetchCreditsIfNeeded() {
        guard !preview, !repairingSource, displayPause == .none, quotaFeed.canPrefetchCredits else { return }
        let now = Date()
        guard case .available(let snapshot, false) = quotaReading.display(
            now: now.timeIntervalSince1970, uptime: ProcessInfo.processInfo.systemUptime),
            snapshot.hasUsableWindow(at: now) else { return }
        overviewPresentation.prefetchCreditDetails(count: snapshot.reset_credits_available,
                                                   now: now, load: loadCreditDetails)
    }

    private func loadCreditDetails(_ id: UUID) {
        quotaFeed.refreshManually(creditDetails: true) { [weak self] response in
            if case .creditDetails(let dates) = response {
                self?.overviewPresentation.finishCreditDetails(id, result: .loaded(dates))
            } else {
                self?.overviewPresentation.finishCreditDetails(id, result: .failed)
            }
        }
    }

    private func currentOverview() -> QuotaOverviewPopover {
        if let overviewPopover { return overviewPopover }
        let popover = QuotaOverviewPopover(presentation: overviewPresentation) { [weak self] in
            self?.performOverviewAction($0)
        }
        overviewPopover = popover
        return popover
    }

    @objc(mouseEntered:) private func prepareFirstMenu(_ event: NSEvent) {
        guard let button = statusItem?.button, let area = event.trackingArea,
              button.trackingAreas.contains(where: { $0 === area }) else { return }
        button.removeTrackingArea(area)
        guard overviewPopover == nil else { return }
        updateSetup(showing: true)
        currentOverview().prepareMenu(for: button)
    }

    // A matching exit may already be queued when the one-shot area is removed.
    @objc(mouseExited:) private func menuTrackingEnded(_ event: NSEvent) {}

    func toggleQuotaOverview(relativeTo anchor: NSView, cancelMenuSession: (() -> Void)? = nil) {
        guard anchor.window != nil else { return }
        if overviewPopover?.closeIfShown(relativeTo: anchor) == true { return }
        completeComposerRequest()
        updateSetup(showing: true)
        let above = anchor === view
        let edge: NSRectEdge = above == anchor.isFlipped ? .minY : .maxY
        currentOverview().show(relativeTo: anchor, preferredEdge: edge,
                               windowCount: overviewPresentation.overview.windows.count,
                               cancelMenuSession: cancelMenuSession)
    }

    @objc private func openMenuBarOverview(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseDown || event.modifierFlags.contains(.control) {
            overviewPopover?.close()
            let menu = view.shortcutMenu(for: self, showsComposer: composerTrackingEnabled)
            NSMenu.popUpContextMenu(menu, with: event, for: sender)
            return
        }
        toggleQuotaOverview(relativeTo: sender)
    }

    private func updateStatusItem() {
        if displayMode.showsMenuBar {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                let button = item.button
                button?.imagePosition = .imageLeading
                button?.target = self
                button?.action = #selector(openMenuBarOverview(_:))
                if let button { QuotaMenuPressView.install(on: button) }
                #if canImport(AppKit, _version: 2775)
                if #available(macOS 27.0, *) { item.expandedInterfaceDelegate = self }
                #endif
                if overviewPopover == nil {
                    button?.addTrackingArea(NSTrackingArea(rect: .zero,
                        options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
                }
                button?.setAccessibilityLabel(preferences.language.text("Codex 额度", "Codex quota"))
                statusItem = item
            }
            updateMenuBarReading()
        } else if let item = statusItem {
            if overviewPopover?.anchorView === item.button { overviewPopover?.close() }
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            statusItemSpokenReading = nil
            menuWarning = MenuBarQuotaWarning()
        }
    }

    private func updateMenuBarReading() {
        guard let button = statusItem?.button else { return }
        let apiKey = quotaReading.failure == .apiKey
        let icon = QuotaFormatter.menuBarIcon(apiKey ? [] : view.entries)
        if button.image !== icon { button.image = icon }
        let red = menuWarning.redIndices(at: ProcessInfo.processInfo.systemUptime)
        let title = apiKey ? NSAttributedString(string: "API Key") : QuotaFormatter.menuBarTitle(view.entries, redIndices: red)
        if !button.attributedTitle.isEqual(to: title) { button.attributedTitle = title }
        if statusItemSpokenReading != view.quotaLabel {
            statusItemSpokenReading = view.quotaLabel
            button.setAccessibilityValue(view.quotaLabel)
            button.toolTip = view.quotaLabel
        }
    }

    private func startComposerTracking() {
        guard composerTrackingEnabled, !preview, positionTimer == nil else { return }
        // Keep the recovery cadence used for missing AX notifications.
        positionTimer = PlacementRecoverySchedule.scheduleFallback { [weak self] in
            guard let self else { return }
            let hasPlacementWork = self.placementRetry != nil || self.placementInFlight
            guard !self.recoverySchedule.coversFallback(hasPlacementWork: hasPlacementWork) else { return }
            self.suppressPlacementQuotaHints = false
            self.requireApplicationWindow = true
            self.requestPlacement(periodic: true)
        }
        if automaticPlacementEnabled,
           let target = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first {
            prepareObserver(for: target.processIdentifier)
        }
    }

    private func prepareObserver(for pid: pid_t) {
        guard observingPID != pid else { return }
        observingPID = pid
        let events = composerEvents
        placementQueue.async { events.observe(pid: pid, elements: []) }
    }

    private func suspendObserver() {
        guard observingPID != nil else { return }
        observingPID = nil
        let events = composerEvents
        placementQueue.async { events.suspend() }
    }

    private func changeDisplayMode(_ mode: QuotaDisplayMode) {
        overviewPresentation.cancelComposerRequest()
        guard mode != displayMode else { return }
        let previouslyEnabled = composerTrackingEnabled
        displayMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: QuotaDisplayMode.preferenceKey)
        updateStatusItem()
        preferencesWindow?.update(preferences: preferences, mode: mode)
        updateComposerTracking(previouslyEnabled: previouslyEnabled)
    }

    private func setDisplayPause(_ pause: QuotaDisplayPause) {
        guard pause != displayPause else { return }
        overviewPresentation.cancelComposerRequest()
        let previouslyEnabled = composerTrackingEnabled
        displayPause = pause
        displayPause.save(to: .standard)
        schedulePauseEnd()
        preferencesWindow?.showPause(pause)
        updateComposerTracking(previouslyEnabled: previouslyEnabled)
    }

    private func schedulePauseEnd() {
        pauseTimer?.invalidate()
        pauseTimer = nil
        guard case .until(let date) = displayPause else { return }
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            self?.setDisplayPause(.none)
        }
        RunLoop.main.add(timer, forMode: .common)
        pauseTimer = timer
    }

    private func updateComposerTracking(previouslyEnabled: Bool) {
        if previouslyEnabled != composerTrackingEnabled {
            windowGeneration &+= 1
            suppressPlacementQuotaHints = false
            requireApplicationWindow = true
            placementSignals = ComposerEventBatch()
            openMenus.reset()
            horizontalTracking.cancel()
            cancelPlacementRetry(traceReason: "display-mode")
            placementStatus = nil
            placementGap.reset()
            manualRelocation.reset()
            pendingRelocationVisibility = nil
            overviewPresentation.relocation = nil
            if composerTrackingEnabled {
                startComposerTracking()
                requestPlacement()
            } else {
                positionTimer?.invalidate()
                positionTimer = nil
                placementWork?.cancel()
                placementWork = nil
                placementRequests = PlacementRequestBatch()
                backgroundVisibility?.enterForeground()
                backgroundVisibility?.remember(nil)
                if overviewPopover?.anchorView === view { overviewPopover?.close() }
                panel.orderOut(nil)
                suspendObserver()
            }
        }
        render()
        publishLaunchStatus()
    }

    private func openCodexForSetup() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: targetBundleID) else {
            overviewPresentation.openError = true
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            if error != nil { DispatchQueue.main.async { self?.overviewPresentation.openError = true } }
        }
    }

    @objc fileprivate func openAccessibilitySettings() {
        guard !preview, composerTrackingEnabled || overviewPresentation.awaitingComposerAccess,
              !automaticPlacementEnabled else { return }
        let workspace = NSWorkspace.shared
        if !workspace.open(QuotaAccessibilitySettings.paneURL),
           let settings = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            workspace.open(settings)
        }
    }

    private func chooseQuotaSource() {
        guard !repairingSource, let window = setupWindow?.window else { return }
        let app = QuotaAppLocation.current
        let home = FileManager.default.homeDirectoryForCurrentUser
        let panel = NSOpenPanel()
        panel.message = preferences.language.text("选择使用 ChatGPT 登录的 Codex CLI。将沿用当前账号目录，并先验证新来源可以读取额度。",
                                                  "Select a Codex CLI signed in with ChatGPT. The indicator will verify that it can read quota using the current account directory.")
        panel.prompt = preferences.language.text("验证并保存", "Verify and save")
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        let saved = PythonRuntime.installedReaderEnvironment([:], bundle: app, home: home)
        if let path = saved["CODEX_QUOTA_CODEX"] {
            let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue {
                panel.directoryURL = directory
            }
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let executable = panel.url?.path else { return }
            self.repairingSource = true
            self.sourceRepairMessage = self.preferences.language.text("正在验证登录和额度…", "Verifying sign-in and quota…")
            self.overviewPresentation.showSourceRepair(self.sourceRepairMessage, busy: true)
            self.dismissRefreshFeedback?.cancel()
            self.showRefreshFeedback(nil)
            self.quotaFeed.withReaderStopped { [weak self] in
                let result = Result { try CodexCLIConfiguration.repair(executable: executable, app: app, home: home) }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.repairingSource = false
                    let repaired: Bool
                    switch result {
                    case .success:
                        repaired = true
                        self.sourceRepairMessage = self.preferences.language.text("额度来源已更新。", "Quota source updated.")
                        self.quotaAlerts.invalidateObservation()
                        self.quotaHistory.invalidateObservation()
                        self.overviewPresentation.showTrends([:])
                        self.overviewPresentation.clearCreditDetails()
                        self.quotaReading.update(.accountChanged(loggedOut: false), uptime: ProcessInfo.processInfo.systemUptime)
                        self.render()
                    case .failure(let error):
                        repaired = false
                        self.sourceRepairMessage = self.preferences.language.message(for: error)
                    }
                    self.overviewPresentation.showSourceRepair(self.sourceRepairMessage, busy: false)
                    self.quotaFeed.start(active: self.setupCodexIsActive, afterSourceRepair: repaired)
                }
            }
        }
    }

    private func updateSetup(showing: Bool = false, reading: QuotaReading.Display? = nil, renderedAt: Date? = nil) {
        if overviewPopover?.anchorView === view, !panel.isVisible { overviewPopover?.close() }
        let popoverShown = overviewPopover?.isShown == true
        guard showing || setupWindow?.window?.isVisible == true || popoverShown else { return }
        let now = renderedAt ?? Date()
        let current = reading ?? quotaReading.display(now: now.timeIntervalSince1970,
                                                      uptime: ProcessInfo.processInfo.systemUptime)
        let language = preferences.language
        let snapshot: QuotaSnapshot?
        let cached: Bool
        let failure: String?
        var checkingAccount = false
        switch current {
        case .available(let data, let usesCache):
            if preferences.policy == .fiveHour,
               let first = data.windows.first, let index = data.windows.firstIndex(where: {
                   $0.bucket == first.bucket && $0.window_minutes == 300
               }), index != 0 {
                var ordered = data.windows
                ordered.insert(ordered.remove(at: index), at: 0)
                snapshot = data.replacingWindows(ordered)
            } else {
                snapshot = data
            }
            cached = usesCache
            failure = usesCache ? quotaReading.failure?.presentation(in: language)?.detail : nil
        case .waiting, .checkingAccount:
            snapshot = nil
            cached = false
            failure = nil
            if case .checkingAccount = current { checkingAccount = true }
        case .unavailable:
            snapshot = nil
            cached = false
            if QuotaDistribution.current == .direct && quotaFeed.source == .desktop && quotaReading.failure == .login {
                failure = language.text("请在 Codex 桌面版登录 ChatGPT，登录后将自动读取额度。",
                                        "Sign in to ChatGPT in Codex Desktop. Quota will refresh automatically.")
            } else if QuotaDistribution.current == .direct && quotaFeed.source == .desktop &&
                        (quotaReading.failure == .cliMissing || quotaReading.failure == .cliLaunch) {
                failure = language.text("请安装或更新 Codex 桌面版，打开后将自动重试。",
                                        "Install or update Codex Desktop. The indicator will retry automatically.")
            } else {
                failure = quotaReading.failure?.presentation(in: language)?.detail ?? language.text("请检查 ChatGPT 登录状态和网络，再刷新额度。", "Check your ChatGPT sign-in and network connection, then try again.")
            }
        }
        let overview = QuotaSetupOverview(
            trusted: automaticPlacementEnabled, codexActive: setupCodexIsActive,
            aligned: confirmedComposerVisible,
            obstructed: placementStatus == .obstructed, snapshot: snapshot, cached: cached,
            lastResetCount: cached ? quotaReading.snapshot?.reset_credits_available : nil,
            quotaFailure: failure, apiKeyBilling: quotaReading.failure == .apiKey,
            canRepairSource: installedForSourceRepair &&
                (quotaReading.failure == .cliMissing || quotaReading.failure == .cliLaunch),
            appearance: view.quotaAppearance, mode: displayMode, now: now,
            retryAt: quotaReading.estimatedRetry(at: now, uptime: ProcessInfo.processInfo.systemUptime),
            paused: displayPause != .none, language: language, quotaSource: quotaFeed.source.label(in: language),
            historyEnabled: preferences.historyEnabled, checkingAccount: checkingAccount,
            needsDesktopSignIn: QuotaDistribution.current == .direct && quotaFeed.source == .desktop && quotaReading.failure == .login,
            policy: preferences.policy, selection: periodSelection)
        overviewPresentation.update(overview)
        setupWindow?.layout(for: overview, on: panel.screen)
        if popoverShown { overviewPopover?.layout(windowCount: overview.windows.count) }
    }

    private func initialPosition() -> NSPoint {
        let defaults = UserDefaults.standard
        let size = panel.frame.size
        if defaults.object(forKey: positionXKey) != nil && defaults.object(forKey: positionYKey) != nil {
            let point = NSPoint(x: defaults.double(forKey: positionXKey), y: defaults.double(forKey: positionYKey))
            let proposed = NSRect(origin: point, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(proposed) }) { return point }
        }
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: visible.maxX - size.width - 12, y: visible.minY + 175)
    }

    private func savePosition(_ point: NSPoint) {
        let defaults = UserDefaults.standard
        defaults.set(Double(point.x), forKey: positionXKey)
        defaults.set(Double(point.y), forKey: positionYKey)
        let overlay = NSRect(origin: point, size: panel.frame.size)
        if !preview, let window = frontmostCodexWindow(), window.contains(overlay) {
            defaults.set(Double(window.maxX - overlay.maxX), forKey: anchorRightKey)
            defaults.set(Double(overlay.minY - window.minY), forKey: anchorBottomKey)
        } else {
            defaults.removeObject(forKey: anchorRightKey)
            defaults.removeObject(forKey: anchorBottomKey)
        }
    }

    private func frontmostCodexWindow() -> NSRect? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == targetBundleID,
              let primaryScreen = NSScreen.screens.first,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {
            guard window[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 240, rect.height >= 150 else { continue }
            // Window Server positions use the primary display's top-left origin.
            return NSRect(x: rect.minX, y: primaryScreen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        return nil
    }

    private func followWindow() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: anchorRightKey) != nil,
              defaults.object(forKey: anchorBottomKey) != nil,
              let window = frontmostCodexWindow() else { return }
        let right = CGFloat(defaults.double(forKey: anchorRightKey))
        let bottom = CGFloat(defaults.double(forKey: anchorBottomKey))
        let point = NSPoint(
            x: max(window.minX, window.maxX - panel.frame.width - right),
            y: min(window.minY + bottom, window.maxY - panel.frame.height)
        )
        if panel.frame.origin != point { panel.setFrameOrigin(point) }
    }

    private func frontmostApplication(_ context: String) -> NSRunningApplication? {
        mainActivity.measure("foreground.\(context).application") { NSWorkspace.shared.frontmostApplication }
    }

    private func foregroundPID(_ app: NSRunningApplication, context: String) -> pid_t {
        mainActivity.measure("foreground.\(context).pid") { app.processIdentifier }
    }

    private func frontmostTarget(_ context: String) -> NSRunningApplication? {
        let app = frontmostApplication(context)
        let result = foregroundIdentity.evaluate(app, sameInstance: { previous, current in
            mainActivity.measure("foreground.\(context).identity") { previous.isEqual(current) }
        }, bundleID: { current in
            mainActivity.measure("foreground.\(context).bundle") { current.bundleIdentifier }
        })
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextIdentityReport || (result.reused && foregroundIdentity.reuses == 1) {
            nextIdentityReport = now + 30
            mainActivity.reportForegroundIdentity(reads: foregroundIdentity.bundleReads,
                reuses: foregroundIdentity.reuses, unavailable: foregroundIdentity.unavailable)
        }
        return result.isTarget ? app : nil
    }

    private func targetIsFrontmost() -> Bool {
        preview || frontmostTarget("target-check") != nil
    }

    private func relocateComposer() {
        guard automaticPlacementEnabled, manualRelocation.begin() else { return }
        overviewPresentation.relocation = manualRelocation.feedback
        guard targetIsFrontmost() else {
            finishRelocation(.interrupted)
            return
        }
        suppressPlacementQuotaHints = true
        windowGeneration &+= 1
        requireApplicationWindow = true
        horizontalTracking.cancel()
        requestPlacement()
    }

    private func finishRelocation(_ result: QuotaManualRelocation.Feedback, matching request: UUID? = nil) {
        guard manualRelocation.finish(result, matching: request) else { return }
        pendingRelocationVisibility = nil
        overviewPresentation.relocation = manualRelocation.feedback
    }

    private func confirmRelocationVisibility(matching request: UUID, pid: pid_t, generation: Int,
                                             anchorSampledAt: TimeInterval?, frameChanged: Bool) {
        let visible = !frameChanged && confirmedComposerVisible
        if let feedback = QuotaManualRelocation.alignmentFeedback(ordered: panel.isVisible, visible: visible) {
            finishRelocation(feedback, matching: request)
            return
        }
        pendingRelocationVisibility = RelocationVisibility(request: request, pid: pid, generation: generation,
                                                           frame: panel.frame, anchorSampledAt: anchorSampledAt)
        // The compositor can report exposure after orderFront returns.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            self?.resolveRelocationVisibility(matching: request, timedOut: true)
        }
    }

    private func resolveRelocationVisibility(matching request: UUID? = nil, timedOut: Bool = false) {
        guard let pending = pendingRelocationVisibility, request == nil || request == pending.request else { return }
        guard windowGeneration == pending.generation, panel.frame == pending.frame, automaticPlacementEnabled,
              frontmostTarget("manual-visibility")?.processIdentifier == pending.pid,
              pending.anchorSampledAt.map({ placementSignals.supersedes(sampledAt: $0) }) != true else {
            finishRelocation(.interrupted, matching: pending.request)
            return
        }
        let feedback = placementStatus == .obstructed ? QuotaManualRelocation.Feedback.obstructed :
            QuotaManualRelocation.alignmentFeedback(ordered: panel.isVisible, visible: confirmedComposerVisible, timedOut: timedOut)
        if let feedback { finishRelocation(feedback, matching: pending.request) }
    }

    private func requestPlacement(beforeSchedule: (() -> Void)? = nil, invalidatesBackground: Bool = false,
                                  periodic: Bool = false) {
        guard panel != nil, composerTrackingEnabled else { return }
        if invalidatesBackground { backgroundVisibility?.invalidate() }
        guard targetIsFrontmost() else {
            return
        }
        beforeSchedule?()
        cancelPlacementRetry(traceReason: "new-request")
        recoverySchedule.reset(at: ProcessInfo.processInfo.systemUptime)
        placementRequests.add(periodic: periodic)
        guard !placementInFlight, placementWork == nil else { return }
        let scheduledAt = ProcessInfo.processInfo.systemUptime
        placementWork = PrecisePlacementTimer(after: 0.008) { [weak self] in
            guard let self else { return }
            self.placementWork = nil
            let fallbackRequested = self.placementRequests.takePeriodic()
            self.updatePlacement(schedule: PlacementSchedule(created: scheduledAt, due: scheduledAt + 0.008,
                fired: ProcessInfo.processInfo.systemUptime), periodic: fallbackRequested)
        }
    }

    private func traceRecovery(_ phase: String, _ fields: @autoclosure () -> String) {
        guard let start = recoveryTraceStart, let session = recoveryTraceSession else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard recoveryCapture.activeSession(at: now) == session else { return }
        composerLocator.recordTrace("Placement recovery: phase=\(phase) episode=\(recoveryTraceEpisode) episode_ms=\(Int((now - start) * 1000)) \(fields())", routine: false)
    }

    private func cancelPlacementRetry(traceReason: String) {
        placementRetry?.cancel()
        placementRetry = nil
        if let attempt = recoveryTracePending {
            traceRecovery("cancelled", "attempt=\(attempt) reason=\(traceReason)")
            recoveryTracePending = nil
        }
    }

    private func traceRecoveryFiring(_ attempt: Int?, dueAt: TimeInterval, firedAt: TimeInterval) -> Int? {
        guard let attempt, let session = recoveryTraceSession, recoveryTracePending == attempt,
              recoveryCapture.activeSession(at: firedAt) == session else { return nil }
        recoveryTracePending = nil
        traceRecovery("fired", "attempt=\(attempt) late_ms=\(Int(max(0, firedAt - dueAt) * 1000))")
        return attempt
    }

    private func recoverPlacementIfNeeded(_ needed: Bool, searching: Bool, modelHitUnconfirmed: Bool,
                                          modelFollowUpAt: TimeInterval?, transientLoss: Bool,
                                          controlsMissing: Bool, waitForMissingAnchor: Bool,
                                          waitForMissingEditor: Bool, questionHitUnconfirmed: Bool) {
        guard needed else { return }
        guard targetIsFrontmost() else {
            traceRecovery("stopped", "reason=not-frontmost")
            return
        }
        let scheduledAt = ProcessInfo.processInfo.systemUptime
        guard let retry = recoverySchedule.next(at: scheduledAt, searching: searching, controlsMissing: controlsMissing,
                                                modelHitUnconfirmed: modelHitUnconfirmed, modelFollowUpAt: modelFollowUpAt,
                                                waitForMissingAnchor: waitForMissingAnchor,
                                                waitForMissingEditor: waitForMissingEditor, transientLoss: transientLoss,
                                                questionHitUnconfirmed: questionHitUnconfirmed) else {
            traceRecovery("stopped", "reason=deadline searching=\(searching)")
            return
        }
        let retryDelay = retry.delay
        let modelRetry = retry.modelRetry
        let attempt: Int?
        if recoveryTraceStart != nil, let session = recoveryTraceSession,
           recoveryCapture.activeSession(at: scheduledAt) == session {
            recoveryTraceRound += 1
            attempt = recoveryTraceRound
            recoveryTracePending = attempt
        } else { attempt = nil }
        placementRetry = retry.schedule { [weak self] in
            guard let self else { return }
            self.placementRetry = nil
            if retry.precise {
                let firedAt = ProcessInfo.processInfo.systemUptime
                let tracedAttempt = self.traceRecoveryFiring(attempt, dueAt: scheduledAt + retryDelay, firedAt: firedAt)
                if let modelRetry {
                    let phase = modelRetry.followUpAt != nil ? "midpoint" : (modelFollowUpAt != nil ? "follow-up" : "short")
                    self.placementLog.notice("Model visibility retry: delay_ms=\(Int(retryDelay * 1000)) fired_ms=\(Int((firedAt - scheduledAt) * 1000)) at=\(Int(firedAt * 1000)) phase=\(phase)")
                } else {
                    self.placementLog.notice("Composer controls retry: delay_ms=\(Int(retryDelay * 1000)) fired_ms=\(Int((firedAt - scheduledAt) * 1000)) at=\(Int(firedAt * 1000))")
                }
                self.updatePlacement(reason: "recovery", schedule: PlacementSchedule(created: scheduledAt,
                    due: scheduledAt + retryDelay, fired: firedAt), modelFollowUpAt: modelRetry?.followUpAt,
                    traceAttempt: tracedAttempt)
            } else {
                let tracedAttempt = attempt.flatMap {
                    self.traceRecoveryFiring($0, dueAt: scheduledAt + retryDelay, firedAt: ProcessInfo.processInfo.systemUptime)
                }
                self.updatePlacement(reason: retry.anchorWatch ? "anchor-watch" : "recovery", traceAttempt: tracedAttempt)
            }
        }
        if let attempt { traceRecovery("scheduled", "attempt=\(attempt) delay_ms=\(Int(retryDelay * 1000)) searching=\(searching)") }
    }

    private func scheduleRingCheck(pid: pid_t, after delay: TimeInterval, reason: String) {
        let scheduledAt = ProcessInfo.processInfo.systemUptime
        let action = { [weak self] in
            self?.placementRetry = nil
            self?.updatePlacement(probePID: pid, reason: reason,
                schedule: PlacementSchedule(created: scheduledAt, due: scheduledAt + delay,
                    fired: ProcessInfo.processInfo.systemUptime))
        }
        // A visible anchor's 200ms watch must not accumulate the additional
        // 70-90ms scheduling delay observed with asyncAfter during sidebar movement.
        // Keep the interval and one-shot behavior; unavailable 750ms checks
        // and recovery still use their existing scheduling policy.
        if reason == "probe32" || reason == "reflow-watch" ||
           (reason == "position-watch" && delay <= 0.2) {
            placementRetry = PrecisePlacementTimer(after: delay, action: action)
        } else {
            let check = DispatchWorkItem(block: action)
            placementRetry = check
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: check)
        }
    }

    private func updatePlacement(probePID: pid_t? = nil, reason: String = "request", schedule: PlacementSchedule? = nil,
                                 modelFollowUpAt: TimeInterval? = nil, traceAttempt: Int? = nil, periodic: Bool = false) {
        guard composerTrackingEnabled else { return }
        if preview {
            if !panel.isVisible { panel.orderFrontRegardless() }
            return
        }
        guard let app = frontmostTarget("lookup-entry") else {
            placementGap.reset()
            finishRelocation(.interrupted)
            if let traceAttempt { traceRecovery("skipped", "attempt=\(traceAttempt) reason=not-frontmost") }
            horizontalTracking.cancel()
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        guard automaticPlacementEnabled else {
            placementGap.reset()
            if observingPID != nil {
                windowGeneration &+= 1
                requireApplicationWindow = true
                openMenus.reset()
                suspendObserver()
            }
            finishRelocation(.interrupted)
            if let traceAttempt { traceRecovery("skipped", "attempt=\(traceAttempt) reason=permission") }
            showManualPlacement(status: .waitingForPermission)
            return
        }
        guard !placementInFlight else {
            if let traceAttempt { traceRecovery("skipped", "attempt=\(traceAttempt) reason=in-flight") }
            return
        }
        let pid = foregroundPID(app, context: "lookup-entry")
        if let probePID, probePID != pid {
            if let traceAttempt { traceRecovery("skipped", "attempt=\(traceAttempt) reason=different-pid") }
            return
        }
        prepareObserver(for: pid)
        let manualRequest = manualRelocation.take()
        let manual = manualRequest != nil
        placementInFlight = true
        let sizes = view.fittingSizes
        let locator = composerLocator
        let events = composerEvents
        let signals = placementSignals
        let menus = openMenus.elements
        let allowQuotaHint = !manual && !suppressPlacementQuotaHints
        placementSignals = ComposerEventBatch()
        let generation = windowGeneration
        let checkKnownWindow = !manual && ComposerPlacement.shouldCheckKnownWindow(
            requiresApplication: requireApplicationWindow, hasLayoutEvents: signals.count > 0,
            hasPositionProbe: probePID != nil, isRecovery: reason == "recovery")
        requireApplicationWindow = false
        let trigger = manual ? "manual-placement" : (signals.count > 0 ? "ax" : reason)
        let isWatch = reason == "position-watch"
        let queuedAt = ProcessInfo.processInfo.systemUptime
        let capture = recoveryCapture.activeSession(at: queuedAt)
        let submission = MainDeliveryStamp()
        let submitAt = ProcessInfo.processInfo.systemUptime
        placementQueue.async { [weak self] in
            let beganAt = ProcessInfo.processInfo.systemUptime
            defer { events.recordQueueWork("lookup-total", start: beganAt, end: ProcessInfo.processInfo.systemUptime) }
            if manual { locator.invalidateLastPlacement() }
            let wasTrackingQuestion = locator.trackingQuestion
            let probe = manual || signals.windowGeometryNotified ? nil : probePID.map { locator.probeRing(pid: $0) }
            let runLookup = probe == nil || probe?.state == .moved || probe?.state == .detached || probe?.state == .revalidate
            let location = runLookup ? locator.locateForPresentation(pid: pid, sizes: sizes, checkKnownWindow: checkKnownWindow, trigger: trigger,
                                                   openMenus: menus,
                                                   collectClearance: capture != nil, windowGeometryNotified: signals.windowGeometryNotified,
                                                   onShrink: { [weak self] bounds in
                // Reject an out-of-window panel before a slow AX search.
                // Only the final, fully validated result can move or show it.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.placementInFlight, self.windowGeneration == generation,
                          self.isAutomaticallyAligned, self.panel.isVisible,
                          let top = self.primaryScreenMaxY else { return }
                    let frame = self.panel.frame
                    let current = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
                    if !bounds.contains(current) {
                        self.panel.orderOut(nil)
                        self.logPresentation()
                    }
                }
            }) : nil
            let hostNumber = self?.lookupWindowNumber
            let recoveryFields = capture != nil && runLookup ? locator.recoveryTraceFields(startedAt: beganAt) : nil
            let rejection = runLookup ? locator.placementRejection : nil
            let nativeAnchor = locator.hasVisibleTrackingAnchor
            let trackingQuestion = locator.trackingQuestion
            let questionHitUnconfirmed = runLookup && locator.questionHitUnconfirmed
            let movingQuestion = questionHitUnconfirmed &&
                (locator.questionMotionDetected || (wasTrackingQuestion && probe?.state == .moved))
            let windowSource = runLookup ? locator.windowReadSource : "none"
            let ring = runLookup ? locator.ringSample.flatMap { $0.at >= beganAt ? $0 : nil } : nil
            let anchorSampledAt = runLookup ? locator.anchorSampledAt.flatMap { $0 >= beganAt ? $0 : nil } : nil
            let checkReflow = (probePID == nil || isWatch) && runLookup && locator.composerResizedHorizontally
            let needsRecovery = locator.needsRecovery
            let backgroundAnchor: BackgroundVisibilityAnchor?
            if case .aligned? = location, !needsRecovery, let source = locator.backgroundSnapshot {
                backgroundAnchor = BackgroundVisibilityAnchor(pid: pid, window: source.window,
                    editor: source.editor, indicator: source.indicator, windowFrame: source.windowFrame,
                    editorFrame: source.editorFrame, indicatorFrame: source.indicatorFrame,
                    overlayFrame: source.overlayFrame, screenWindowFrame: source.screenWindowFrame)
            } else { backgroundAnchor = nil }
            let controlsMissing: Bool
            if case .indicatorUnavailable? = location { controlsMissing = locator.canRetryMissingControlsSoon }
            else { controlsMissing = false }
            let searchInProgress = locator.searchInProgress
            let waitForMissingAnchor = runLookup && locator.canWatchMissingAnchor
            let waitForMissingEditor = runLookup && locator.canWatchMissingEditor
            let editorScan = runLookup ? locator.completedEditorScan : nil
            let quotaActivity = allowQuotaHint && !isWatch && reason != "reflow-watch" && reason != "anchor-watch" && runLookup && locator.quotaActivity
            let completedAt = ProcessInfo.processInfo.systemUptime
            let priorWork = beganAt - queuedAt >= 0.016
                ? events.queueWorkSummary(start: submitAt, end: beganAt) : "not-needed"
            let handoff = MainDeliveryStamp()
            let submittedAt = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async {
                guard let self = self else { return }
                let deliveredAt = ProcessInfo.processInfo.systemUptime
                defer {
                    self.mainActivity.placementSubmission(prepared: queuedAt, submit: submitAt,
                        returned: submission.returnedAt, started: beganAt, priorWork: priorWork)
                }
                self.mainActivity.delivery(ready: completedAt, submit: submittedAt,
                    returned: handoff.returnedAt, delivered: deliveredAt)
                let mainCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let previousSteps = self.mainSteps
                self.mainSteps = []
                let queueWait = Int((beganAt - queuedAt) * 1000)
                let mainWait = Int((deliveredAt - completedAt) * 1000)
                if queueWait >= 16 || mainWait >= 16 {
                    let lookup = Int((completedAt - beganAt) * 1000)
                    self.placementLog.notice("Placement delivery: queue_ms=\(queueWait), lookup_ms=\(lookup), main_wait_ms=\(mainWait)")
                }
                self.placementInFlight = false
                let oldFrame = self.measureMainStep("panel.frame", { self.panel.frame })
                let transientLoss = trigger == "ax" && (rejection == .axInterrupted || rejection == .modelHitUnconfirmed)
                    && menus.isEmpty && self.isAutomaticallyAligned && self.panel.isVisible
                var outcome = "discarded"
                defer {
                    // All times use the same monotonic millisecond clock. A
                    // missing sample is distinct from a fresh unchanged x.
                    func sample(_ s: ComposerLocator.RingSample?) -> String {
                        s.map { "\($0.x)@\(Int($0.at * 1000))" } ?? "-"
                    }
                    let applied = Int(ProcessInfo.processInfo.systemUptime * 1000)
                    let steps = self.mainSteps ?? []
                    self.mainSteps = previousSteps
                    let mainSpan = Double(applied) - deliveredAt * 1000
                    if mainSpan >= 16 {
                        let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                        let cpu = mainCPU > 0 && cpuEnd >= mainCPU ? Double(cpuEnd - mainCPU) / 1_000_000 : -1
                        let stamp = Int(deliveredAt * 1000)
                        self.placementLog.notice("Placement main detail: at=\(stamp) trigger=\(trigger) outcome=\(outcome) wall_ms=\(Int(mainSpan)) cpu_ms=\(cpu); nested steps are not additive")
                        for offset in stride(from: 0, to: steps.count, by: 6) {
                            let chunk = steps[offset..<min(offset + 6, steps.count)].map {
                                "\($0.name):wall=\(String(format: "%.2f", $0.wall)):cpu=\(String(format: "%.2f", $0.cpu))"
                            }.joined(separator: ",")
                            self.placementLog.notice("Placement main steps: at=\(stamp) steps=[\(chunk)]")
                        }
                    }
                    let moved = oldFrame != self.panel.frame
                    if isWatch && outcome == "probe-unchanged" && signals.count == 0 {
                        self.quietPositionChecks += 1
                    } else {
                        let routineTrace = outcome == "aligned" && !moved && trigger != "recovery" &&
                            completedAt - beganAt < 0.016 && queueWait < 16 && mainWait < 16 && mainSpan < 16
                        self.composerLocator.recordTrace("Placement trace: trigger=\(trigger) count=\(signals.count) events=\(signals.timestamps) queue_at=\(Int(queuedAt * 1000)) start=\(Int(beganAt * 1000)) window=\(windowSource) probe=\(sample(probe?.sample)) ring=\(sample(ring)) lookup_end=\(Int(completedAt * 1000)) main=\(Int(deliveredAt * 1000)) done=\(applied) outcome=\(outcome) moved=\(moved) quiet_checks=\(self.quietPositionChecks)", routine: routineTrace)
                        self.quietPositionChecks = 0
                    }
                }
                guard self.measureMainStep("validate-access", { self.automaticPlacementEnabled }),
                      self.view.fittingSizes == sizes,
                      self.windowGeneration == generation,
                      self.measureMainStep("validate-frontmost", {
                          self.frontmostApplication("apply-check").map { self.foregroundPID($0, context: "apply-check") } == pid
                      }) else {
                    if let manualRequest { self.finishRelocation(.interrupted, matching: manualRequest) }
                    if let traceAttempt, let capture, self.recoveryCapture.activeSession(at: deliveredAt) == capture {
                        self.traceRecovery("skipped", "attempt=\(traceAttempt) reason=result-invalidated")
                    }
                    self.horizontalTracking.cancel()
                    let fallbackRequested = self.placementRequests.takePeriodic()
                    self.requestPlacement(periodic: fallbackRequested)
                    return
                }
                if let location, case .aligned = location, let anchorSampledAt,
                   self.placementSignals.supersedes(sampledAt: anchorSampledAt) {
                    if let manualRequest { self.finishRelocation(.interrupted, matching: manualRequest) }
                    // An in-window layout event does not change windowGeneration.
                    // Do not show its superseded sample for one frame before
                    // processing the pending layout. Hidden/obstructed results
                    // bypass this gate and continue to take effect immediately.
                    outcome = "superseded"
                    if let traceAttempt, let capture, self.recoveryCapture.activeSession(at: deliveredAt) == capture {
                        self.traceRecovery("skipped", "attempt=\(traceAttempt) reason=superseded")
                    }
                    self.horizontalTracking.cancel()
                    let fallbackRequested = self.placementRequests.takePeriodic()
                    let latest = self.placementSignals.latestLayoutAt ?? anchorSampledAt
                    self.placementLog.notice("Placement superseded: sample_at=\(Int(anchorSampledAt * 1000)) latest_layout=\(Int(latest * 1000)) age_ms=\(Int((deliveredAt - anchorSampledAt) * 1000)); requesting current validated placement")
                    self.requestPlacement(periodic: fallbackRequested)
                    return
                }
                if let location {
                    self.placementRevision &+= 1
                    if case .aligned = location, let hostNumber {
                        self.displayedHost = (pid, hostNumber, generation)
                    } else { self.displayedHost = nil }
                    let previous = (reason == "probe32" || reason == "reflow-watch") ? self.panel.frame : nil
                    self.measureMainStep("apply.total", {
                        self.applyPlacement(location)
                    })
                    self.backgroundVisibility?.remember(backgroundAnchor)
                    switch location {
                    case .indicatorUnavailable, .mainIndicatorUnavailable:
                        self.placementGap.miss(at: deliveredAt, reason: rejection,
                            retry: reason == "recovery" || reason == "anchor-watch",
                            durationMS: Int((deliveredAt - queuedAt) * 1000), scan: editorScan)
                    case .aligned:
                        if let summary = self.placementGap.check(at: deliveredAt, realigned: true) {
                            self.placementLog.notice(summary)
                        }
                    default: self.placementGap.reset()
                    }
                    switch location {
                    case .aligned: outcome = "aligned"
                    case .modelVisibilityUnconfirmed: outcome = "modelVisibilityUnconfirmed"
                    default: outcome = self.placementStatus?.rawValue ?? "unavailable"
                    }
                    if let previous, case .aligned = location, self.panel.frame != previous {
                        self.placementLog.notice("Sidebar reflow follow-up moved the validated panel")
                    }
                    if let manualRequest {
                        switch location {
                        case .aligned:
                            self.confirmRelocationVisibility(matching: manualRequest, pid: pid, generation: generation,
                                                             anchorSampledAt: anchorSampledAt, frameChanged: self.panel.frame != oldFrame)
                        case .obstructed, .modelVisibilityUnconfirmed: self.finishRelocation(.obstructed, matching: manualRequest)
                        default: self.finishRelocation(.notFound, matching: manualRequest)
                        }
                    }
                } else { outcome = probe?.sample == nil ? "probe-unavailable" : "probe-unchanged" }
                if let capture, let recoveryFields, self.recoveryCapture.activeSession(at: deliveredAt) == capture {
                    if self.recoveryTraceSession != capture {
                        self.recoveryTraceSession = capture
                        self.recoveryTraceStart = nil
                        self.recoveryTracePending = nil
                    }
                    if self.recoveryTraceStart == nil, outcome != "aligned", outcome != "retained" {
                        self.recoveryTraceStart = deliveredAt
                        self.recoveryTraceEpisode += 1
                        self.recoveryTraceRound = 0
                    }
                    let recovering = self.recoveryTraceStart != nil
                    if recovering || signals.count > 0 || periodic {
                        let source = periodic && trigger == "request" ? "periodic" : trigger
                        let resultAt = Int((ProcessInfo.processInfo.systemUptime * 1000).rounded(.up))
                        let fields = "trigger=\(source) outcome=\(outcome) ordered=\(self.panel.isVisible) queue_ms=\(queueWait) read_ms=\(Int((completedAt - beganAt) * 1000)) handoff_ms=\(mainWait) \(recoveryFields) periodic=\(periodic) count=\(signals.count) menu_opened=\(signals.menuOpened) menu_closed=\(signals.menuClosed) lookup_at_ms=\(Int(beganAt * 1000)) result_at_ms=\(resultAt) window_generation=\(generation)"
                        if recovering {
                            self.traceRecovery("result", "attempt=\(traceAttempt ?? 0) \(fields)")
                            if outcome == "aligned" { self.recoveryTraceStart = nil }
                        } else {
                            self.composerLocator.recordTrace("Placement recovery: phase=result \(fields)", routine: false)
                        }
                    }
                }
                if quotaActivity, Date().timeIntervalSince(self.lastRefresh) >= 2 {
                    self.lastRefresh = Date()
                    self.measureMainStep("quota-refresh", { self.quotaFeed.refresh() })
                }
                self.measureMainStep("schedule-next", {
                    // A card includes the clearance scan. Permit a short burst
                    // only when a new frame is ready before the 32 ms probe.
                    let quickLookup = trackingQuestion ? deliveredAt - queuedAt < 0.032 : completedAt - beganAt <= 0.016
                    let trackingIsQuick = quickLookup && deliveredAt - completedAt <= 0.008
                    if !trackingIsQuick || !nativeAnchor || !self.panel.isVisible {
                        self.horizontalTracking.cancel()
                    }
                    if let location {
                        if case .aligned = location, !needsRecovery {
                            if checkReflow && trackingIsQuick && nativeAnchor && self.panel.isVisible {
                                self.horizontalTracking.arm(at: deliveredAt, question: trackingQuestion)
                            }
                        } else { self.horizontalTracking.cancel() }
                    } else if probe?.state != .stationary {
                        self.horizontalTracking.cancel()
                    }
                    if self.placementRequests.hasRequest {
                        let fallbackRequested = self.placementRequests.takePeriodic()
                        self.requestPlacement(periodic: fallbackRequested)
                    } else if let location {
                        let unsettled: Bool
                        switch location {
                        case .aligned: unsettled = needsRecovery
                        default: unsettled = true
                        }
                        if !unsettled { self.recoverySchedule.stopAnchorWatch() }
                        if !unsettled && checkReflow && deliveredAt - queuedAt < 0.032 {
                            self.scheduleRingCheck(pid: pid, after: 0.032, reason: "probe32")
                        } else if !unsettled && nativeAnchor && self.panel.isVisible && trackingIsQuick,
                                  let delay = self.horizontalTracking.nextDelay(at: deliveredAt) {
                            self.scheduleRingCheck(pid: pid, after: delay, reason: "reflow-watch")
                        } else if !unsettled && nativeAnchor && self.panel.isVisible {
                            self.scheduleRingCheck(pid: pid, after: 0.2, reason: "position-watch")
                        } else {
                            if unsettled {
                                self.recoverySchedule.beginAfterLoss(at: deliveredAt, reason: reason,
                                    questionProbe: wasTrackingQuestion && probePID != nil, movingQuestion: movingQuestion)
                            }
                            let modelHitUnconfirmed: Bool
                            if case .modelVisibilityUnconfirmed = location { modelHitUnconfirmed = true }
                            else { modelHitUnconfirmed = false }
                            self.recoverPlacementIfNeeded(unsettled, searching: searchInProgress,
                                modelHitUnconfirmed: modelHitUnconfirmed, modelFollowUpAt: modelFollowUpAt,
                                transientLoss: transientLoss, controlsMissing: controlsMissing,
                                waitForMissingAnchor: waitForMissingAnchor,
                                waitForMissingEditor: waitForMissingEditor, questionHitUnconfirmed: questionHitUnconfirmed)
                        }
                    } else if nativeAnchor && self.panel.isVisible {
                        // AX can omit every notification for a sidebar drag. An unchanged
                        // position costs one read; only a changed or detached anchor
                        // starts full ownership, visibility and collision validation.
                        if trackingIsQuick && probe?.state == .stationary,
                           let delay = self.horizontalTracking.nextDelay(at: deliveredAt) {
                            self.scheduleRingCheck(pid: pid, after: delay, reason: "reflow-watch")
                        } else {
                            self.scheduleRingCheck(pid: pid, after: probe?.state == .unavailable ? 0.75 : 0.2,
                                                   reason: "position-watch")
                        }
                    }
                })
            }
            handoff.recordReturn(at: ProcessInfo.processInfo.systemUptime)
            if runLookup { events.observe(pid: pid, elements: locator.observationElements) }
        }
        submission.recordReturn(at: ProcessInfo.processInfo.systemUptime)
        // Diagnostic aggregation must not precede submission of visible work.
        if let schedule {
            mainActivity.reportSchedule(reason: reason, created: schedule.created, due: schedule.due,
                fired: schedule.fired, queued: queuedAt)
        }
    }

    private func applyPlacement(_ location: ComposerLocator.Location) {
        defer { logPresentation() }
        switch location {
        case .windowUnavailable:
            showManualPlacement(status: .windowUnavailable)
        case .indicatorUnavailable:
            showManualPlacement(status: .indicatorUnavailable)
        case .mainIndicatorUnavailable:
            setPlacementStatus(.mainIndicatorUnavailable)
            if panel.isVisible { measureMainStep("panel.orderOut", { panel.orderOut(nil) }) }
        case .obstructed, .modelVisibilityUnconfirmed:
            setPlacementStatus(.obstructed)
            if panel.isVisible { measureMainStep("panel.orderOut", { panel.orderOut(nil) }) }
        case .aligned(let frame):
            alignPanel(to: frame)
        }
    }

    private func alignPanel(to frame: CGRect) {
        // AX coordinates use the top of the primary display. Keep only the
        // conversion scalar and discard it when the display setup changes.
        if primaryScreenMaxY == nil {
            alignedDisplayFrames = measureMainStep("screen-read", { NSScreen.screens.map(\.frame) })
            primaryScreenMaxY = alignedDisplayFrames.first?.maxY
        }
        guard let primaryScreenMaxY else { return }
        let origin = NSPoint(x: frame.minX, y: primaryScreenMaxY - frame.maxY)
        let target = NSRect(origin: origin, size: frame.size)
        if panel.frame.width != target.width {
            placementLog.notice("Overlay responsive width: \(Double(target.width))")
        }
        if ComposerPlacement.frameNeedsUpdate(from: panel.frame, to: target) {
            placementLog.notice("Overlay geometry: x=\(Double(target.minX)), y=\(Double(target.minY)), width=\(Double(target.width))")
            if panel.frame.size == target.size {
                measureMainStep("panel.move", { panel.setFrameOrigin(target.origin) })
            } else {
                measureMainStep("panel.resize-display", { panel.setFrame(target, display: true) })
            }
        }
        setPlacementStatus(.aligned)
        if !panel.isVisible { measureMainStep("panel.orderFront", { panel.orderFrontRegardless() }) }
    }

    private func showManualPlacement(status: PlacementStatus) {
        if automaticPlacementEnabled {
            setPlacementStatus(status)
            if panel.isVisible { measureMainStep("panel.orderOut", { panel.orderOut(nil) }) }
            return
        }
        followWindow()
        setPlacementStatus(status)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func setPlacementStatus(_ status: PlacementStatus) {
        guard placementStatus != status else { return }
        placementStatus = status
        placementLog.notice("Overlay placement: \(status.rawValue)")
        measureMainStep("render.total", { render() })
        publishLaunchStatus()
    }

    @objc private func panelVisibilityChanged(_ notification: Notification) {
        resolveRelocationVisibility()
        logPresentation()
        updateSetup()
        publishLaunchStatus()
    }

    private func publishLaunchStatus() {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard let token = installLaunch, uptime < launchReportingUntil,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return }
        let placement = QuotaLaunchStatus.Placement(showsComposer: displayMode.showsComposer, paused: displayPause != .none,
                                                   trusted: automaticPlacementEnabled, codexActive: setupCodexIsActive,
                                                   confirmedVisible: confirmedComposerVisible, obstructed: placementStatus == .obstructed)
        let reading = quotaReading.launchReading(at: Date(), uptime: uptime)
        let report = QuotaLaunchStatus(token: token, version: version, pid: getpid(), reading: reading, placement: placement)
        guard requestedLaunchStatus != report else { return }
        requestedLaunchStatus = report
        launchStatusPublisher.publish(report, until: launchReportingUntil)
    }

    private func logPresentation() {
        guard let panel else { return }
        let state = measureMainStep("presentation-state", {
            // Diagnostic-only: avoid fresh Workspace/Spaces IPC on every move.
            // Real foreground and main-pane/occlusion guards remain unchanged.
            let visible = measureMainStep("presentation.visible", { panel.isVisible })
            let onScreen = measureMainStep("presentation.occlusion", { panel.occlusionState.contains(.visible) })
            return "ordered=\(visible), on_screen=\(onScreen)"
        })
        guard state != lastPresentation else { return }
        lastPresentation = state
        placementLog.notice("Overlay presentation: \(state)")
    }

    @objc private func screenParametersChanged() {
        guard composerTrackingEnabled else { return }
        backgroundVisibility?.invalidate()
        // Display reconfiguration invalidates both the AX conversion and any
        // in-flight result. A panel on the previous display cannot stay up
        // while a new window is being located.
        if isAutomaticallyAligned && panel.isVisible && alignedDisplayFrames != NSScreen.screens.map(\.frame) {
            panel.orderOut(nil)
            logPresentation()
        }
        displayedHost = nil
        primaryScreenMaxY = nil
        windowGeneration &+= 1
        requireApplicationWindow = true
        horizontalTracking.cancel()
        requestPlacement()
    }

    @objc private func desktopLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == targetBundleID else { return }
        quotaFeed.desktopDidLaunch()
    }

    @objc private func foregroundChanged() {
        placementGap.reset()
        defer {
            if setupCodexIsActive { prefetchCreditsIfNeeded() }
            updateSetup()
            publishLaunchStatus()
        }
        if case .until(let date) = displayPause, date <= Date() { setDisplayPause(.none) }
        guard composerTrackingEnabled else {
            setupCodexIsActive = targetIsFrontmost()
            quotaFeed.setActive(setupCodexIsActive)
            completeComposerRequest()
            return
        }
        primaryScreenMaxY = nil
        suppressPlacementQuotaHints = false
        windowGeneration &+= 1
        horizontalTracking.cancel()
        requireApplicationWindow = true
        placementSignals = ComposerEventBatch()
        openMenus.reset()
        defer { logPresentation() }
        let active = targetIsFrontmost()
        setupCodexIsActive = active
        quotaFeed.setActive(active)
        if active {
            backgroundVisibility?.enterForeground()
            requestPlacement()
            render()
        } else {
            finishRelocation(.interrupted)
            cancelPlacementRetry(traceReason: "not-frontmost")
            traceRecovery("stopped", "reason=not-frontmost")
            recoveryTraceStart = nil
            if preview { panel.orderOut(nil) }
            else { backgroundVisibility?.enterBackground() }
        }
    }

    @objc private func backgroundSpaceChanged() {
        guard composerTrackingEnabled else { return }
        backgroundVisibility?.invalidate()
        if targetIsFrontmost() { requestPlacement() }
    }

    private func tick() {
        if placementGap.isTracking, setupCodexIsActive,
           let summary = placementGap.check(at: ProcessInfo.processInfo.systemUptime) {
            placementLog.notice(summary)
        }
        guard overviewPopover?.isShown == true ||
            (composerTrackingEnabled && (targetIsFrontmost() || backgroundVisibility?.isShowing == true)) else {
            if setupWindow?.window?.isVisible == true { updateSetup() }
            return
        }
        render()
    }

    @objc private func quotaClockChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.render()
            self?.scheduleQuotaPresentationChange()
        }
    }

    private func scheduleQuotaPresentationChange() {
        let next = quotaReading.nextPresentationChange(at: Date(), uptime: ProcessInfo.processInfo.systemUptime)
        if quotaPresentationTimer?.fireDate == next { return }
        quotaPresentationTimer?.invalidate()
        quotaPresentationTimer = nil
        guard let next else { return }
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.quotaPresentationTimer = nil
            self.render()
            self.scheduleQuotaPresentationChange()
        }
        quotaPresentationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc func refreshNow() { startManualRefresh(showOnPill: true) }

    private func startManualRefresh(showOnPill: Bool) {
        guard !repairingSource else { return }
        if refreshFeedback == .refreshing {
            if showOnPill {
                showRefreshOnPill = true
                view.refreshFeedback = .refreshing
            }
            return
        }
        dismissRefreshFeedback?.cancel()
        showRefreshOnPill = showOnPill
        showRefreshFeedback(.refreshing)
        quotaFeed.refreshManually { [weak self] result in
            guard let self else { return }
            let feedback: QuotaRefreshFeedback
            let duration: TimeInterval
            switch result {
            case .updated, .creditDetails:
                feedback = .updated
                duration = 2
            case .cooldown, .deferred:
                feedback = .cooldown
                duration = 2
            case .retryAfter(let delay):
                feedback = .retryAt(Date().addingTimeInterval(delay))
                duration = 4
            case .reconnecting:
                feedback = .reconnecting
                duration = 4
            case .failed(let reason):
                feedback = .attention(reason.presentation(in: self.preferences.language)?.label ?? self.preferences.language.text("刷新失败", "Refresh failed"))
                duration = 4
            }
            self.showRefreshFeedback(feedback)
            let dismiss = DispatchWorkItem { [weak self] in
                self?.dismissRefreshFeedback = nil
                self?.showRefreshFeedback(nil)
            }
            self.dismissRefreshFeedback = dismiss
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: dismiss)
        }
    }

    private func showRefreshFeedback(_ feedback: QuotaRefreshFeedback?) {
        refreshFeedback = feedback
        view.refreshFeedback = showRefreshOnPill ? feedback : nil
        overviewPresentation.showRefreshFeedback(feedback)
    }

    private func render() {
        mainActivity.measure("callback.render") { renderContents() }
    }

    private func renderContents() {
        guard let view = view else { return }
        let previousSizes = view.fittingSizes
        let language = preferences.language
        let help: String
        switch placementStatus {
        case .aligned: help = language.text("随输入框移动。点击查看额度概览，右键打开快捷菜单。", "Follows the composer. Click for the quota overview or right-click for the menu.")
        case .windowUnavailable, .indicatorUnavailable: help = language.text("暂未找到输入框旁的圆环，可以拖动调整位置。", "The composer ring wasn’t found. Drag to move the indicator.")
        default: help = language.text("点击查看额度概览。可以拖动调整位置，或右键打开快捷菜单。", "Click for the quota overview, drag to move, or right-click for the menu.")
        }
        let now = Date()
        let reading = quotaReading.display(now: now.timeIntervalSince1970, uptime: ProcessInfo.processInfo.systemUptime)
        if case .available(let data, let cached) = reading {
            let display = measureMainStep("render.format", {
                displayCache.entries(data, now: now, dateStyle: preferences.dateStyle, language: language)
            })
            let indices = periodSelection.indices(for: data.windows, policy: preferences.policy, now: now)
            if statusItem != nil, menuWarning.observe(indices.map { data.windows[$0] }, now: now,
                                                       uptime: ProcessInfo.processInfo.systemUptime, cached: cached) {
                // Only restore the title color. Never query quota or reposition the composer.
                DispatchQueue.main.asyncAfter(deadline: .now() + MenuBarQuotaWarning.duration) { [weak self] in
                    self?.updateMenuBarReading()
                }
            }
            let selected = indices.isEmpty && preferences.policy == .fiveHour
                ? [QuotaFormatter.missingFiveHour(in: language)] : indices.map { display.entries[$0] }
            measureMainStep(display.reused ? "render.assign.cached-format" : "render.assign.new-format", {
                view.entries = selected
                view.cachedReading = cached
                if selected.isEmpty { view.fallbackText = language.text("等待更新…", "Awaiting update…") }
            })
            measureMainStep("render.ax-label", {
                let label = selected.isEmpty ? language.text("等待更新…", "Awaiting update…") : selected.map(\.titleText).joined(separator: " | ")
                view.quotaLabel = cached ? language.text("上次读取的额度，正在重试。", "Last quota reading. Retrying. ") + label : label
            })
            let updated = measureMainStep("render.date", {
                let clock = DateFormatter()
                clock.dateFormat = "HH:mm:ss"
                return clock.string(from: Date(timeIntervalSince1970: data.fetched_at))
            })
            measureMainStep("render.ax-help", {
                let status = cached ? language.text("上次成功 ", "Last successful read ") + updated + language.text(" · 正在重试", " · Retrying") : language.text("更新于 ", "Updated ") + updated
                view.setAccessibilityHelp(status + language.text("。", ". ") + help)
            })
        } else {
            menuWarning = MenuBarQuotaWarning()
            measureMainStep("render.entries", { view.entries = [] })
            view.cachedReading = false
            if quotaReading.snapshot == nil { periodSelection.reset() }
            let detail: String?
            if case .unavailable = reading {
                let failure = quotaReading.failure?.presentation(in: language)
                view.fallbackText = failure?.label ?? language.text("额度不可用", "Quota unavailable")
                detail = failure?.detail
            } else if case .checkingAccount = reading {
                view.fallbackText = language.text("同步中…", "Syncing…")
                detail = language.text("等待所选 Codex CLI 的账号额度。", "Waiting for the selected Codex CLI’s account quota.")
            } else {
                view.fallbackText = quotaReading.snapshot != nil ? language.text("等待更新…", "Awaiting update…") : language.text("读取中…", "Reading…")
                detail = nil
            }
            measureMainStep("render.ax-label", {
                if case .checkingAccount = reading {
                    view.quotaLabel = language.text("Codex 额度等待账号同步", "Codex quota is waiting for account sync")
                } else {
                    view.quotaLabel = "Codex " + view.fallbackText
                }
            })
            measureMainStep("render.ax-help", { view.setAccessibilityHelp(detail.map { $0 + "\n" + help } ?? help) })
        }
        updateMenuBarReading()
        updateSetup(reading: reading, renderedAt: now)
        if previousSizes != view.fittingSizes { refreshPresentationLayout() }
    }

    private func refreshPresentationLayout() {
        if !isAutomaticallyAligned, let size = view.fittingSizes.first, size != panel.frame.size {
            let frame = panel.frame
            panel.setFrame(NSRect(x: frame.maxX - size.width, y: frame.midY - size.height / 2,
                                  width: size.width, height: size.height), display: true)
        }
        suppressPlacementQuotaHints = true
        requestPlacement()
    }

    func applicationWillTerminate(_ notification: Notification) { quotaFeed.stop() }

    @objc func quit() { quotaFeed.stop(); NSApp.terminate(nil) }
}

// The expanded-interface API shipped with AppKit 2775 (macOS 27 SDK).
#if canImport(AppKit, _version: 2775)
@available(macOS 27.0, *)
extension QuotaController: NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ item: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        guard item === statusItem, let button = item.button else { session.cancel(); return }
        toggleQuotaOverview(relativeTo: button, cancelMenuSession: { [weak session] in session?.cancel() })
        if overviewPopover?.anchorView !== button { session.cancel() }
    }

    func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated: Bool) {
        guard item === statusItem, item.expandedInterfaceSession == nil, let button = item.button else { return }
        overviewPopover?.menuSessionDidEnd(for: button)
    }
}
#endif

@main
struct QuotaOverlayApp {
    static var automaticLaunch: Bool {
        let openEvent = NSAppleEventManager.shared().currentAppleEvent
        let service = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]
        let legacyLaunchAgent = service != nil && service == Bundle.main.bundleIdentifier
        return legacyLaunchAgent ||
            openEvent?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil ||
            openEvent?.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsServiceItem)) != nil
    }

    @MainActor private static func notifyLaunchIssue(duplicate: Bool) {
        let arguments = CommandLine.arguments
        guard !arguments.contains(QuotaImageLauncher.handoff),
              QuotaSetupInvitation.showInstanceIssue(distribution: .current, arguments: arguments,
                                                       automaticLaunch: automaticLaunch) else { return }
        QuotaImageLauncher.showInstanceIssue(duplicate: duplicate)
    }

    static func main() {
        QuotaImageLauncher.record(.entered)
        let home = FileManager.default.homeDirectoryForCurrentUser
        if QuotaFirstOpen.acknowledgeIfRequested(in: QuotaAppearance.url.deletingLastPathComponent(), at: QuotaAppLocation.current,
                                                installedApp: home.appendingPathComponent("Applications/Codex Quota Overlay.app"),
                                                version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                                                arguments: CommandLine.arguments) { return }
        let bundle = QuotaAppLocation.current
        if !quotaPreview, QuotaDistribution.current != .legacy {
            let installer = QuotaImageInstall(home: home, sharedApplications: URL(fileURLWithPath: "/Applications"))
            if QuotaImageInstall.isImage(bundle) {
                QuotaImageLauncher.record(.image)
                QuotaImageLauncher.run(source: bundle, installer: installer)
                return
            }
            if installer.conflictsWithPersonalCopy(bundle) {
                QuotaImageLauncher.showPersonalConflict()
                return
            }
        }
        if QuotaDistribution.current == .legacyAtOtherPath {
            QuotaImageLauncher.showUpgrade(at: home.appendingPathComponent("Applications/Codex Quota Overlay.app"))
            return
        }
        QuotaImageLauncher.record(.installed)
        let instance: OverlayInstance?
        do {
            instance = quotaPreview ? nil : try OverlayInstance(in: QuotaAppearance.url.deletingLastPathComponent())
        } catch OverlayInstance.Status.alreadyRunning {
            DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "startup").notice("Overlay instance: duplicate-blocked")
            notifyLaunchIssue(duplicate: true)
            return
        } catch {
            DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "startup").error("Overlay instance: lock-unavailable")
            notifyLaunchIssue(duplicate: false)
            exit(EXIT_FAILURE)
        }
        let app = NSApplication.shared
        let controller = QuotaController()
        app.delegate = controller
        app.run()
        withExtendedLifetime((controller, instance)) {}
    }
}
