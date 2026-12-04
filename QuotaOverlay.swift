import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog
import Darwin

private let targetBundleID = "com.openai.codex"

final class QuotaView: NSView {
    var entries: [QuotaDisplay] = [] { didSet { if entries != oldValue { needsDisplay = true } } }
    var fallbackText = "读取中…" { didSet { if fallbackText != oldValue { needsDisplay = true } } }
    var quotaAppearance = QuotaAppearance.standard {
        didSet {
            layout = QuotaAppearanceLayout(fontSize: quotaAppearance.fontSize)
            needsDisplay = true
        }
    }
    private(set) var layout = QuotaAppearanceLayout(fontSize: QuotaAppearance.standard.fontSize)
    var onPositionChanged: ((NSPoint) -> Void)?
    weak var controller: QuotaController?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "拖动调整位置；右键刷新或退出"
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Codex 额度圆环")
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        guard controller?.isAutomaticallyAligned != true, let window = window else { return }
        window.performDrag(with: event)
        onPositionChanged?(window.frame.origin)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let controller = controller else { return }
        let menu = NSMenu()
        let refresh = NSMenuItem(title: "立即刷新", action: #selector(QuotaController.refreshNow), keyEquivalent: "")
        refresh.target = controller
        menu.addItem(refresh)
        let edit = NSMenuItem(title: "编辑样式配置…", action: #selector(QuotaController.openAppearanceConfig), keyEquivalent: "")
        edit.target = controller
        menu.addItem(edit)
        if !controller.automaticPlacementEnabled {
            let enable = NSMenuItem(title: "启用自动定位…", action: #selector(QuotaController.requestPlacementPermission), keyEquivalent: "")
            enable.target = controller
            menu.addItem(enable)
        }
        let setup = NSMenuItem(title: "设置与显示状态…", action: #selector(QuotaController.showSetup), keyEquivalent: "")
        setup.target = controller
        menu.addItem(setup)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出额度圆环", action: #selector(QuotaController.quit), keyEquivalent: "")
        quit.target = controller
        menu.addItem(quit)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func drawText(_ text: String, in rect: NSRect, weight: NSFont.Weight, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: quotaAppearance.fontSize, weight: weight),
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
        let track = NSBezierPath(ovalIn: ring)
        track.lineWidth = 2
        quotaAppearance.trackColor(remainingPercent: item?.remainingPercent).setStroke()
        track.stroke()
        if let percent = item?.remainingPercent, percent > 0 {
            quotaAppearance.progressColor(remainingPercent: percent).setStroke()
            let progress = NSBezierPath()
            progress.lineWidth = 2
            progress.lineCapStyle = .round
            if percent >= 100 {
                progress.appendOval(in: ring)
            } else {
                // Leave the used portion uncolored counterclockwise from
                // twelve o'clock. In this flipped view the colored arc starts
                // at twelve and extends clockwise by the remaining amount.
                let topAngle: CGFloat = 270
                let remainingAngle = 360 * CGFloat(percent) / 100
                progress.appendArc(withCenter: NSPoint(x: ring.midX, y: ring.midY), radius: ring.width / 2,
                                   startAngle: topAngle, endAngle: topAngle + remainingAngle,
                                   clockwise: false)
            }
            progress.stroke()
        }
        guard let item = item else {
            drawText(fallbackText, in: NSRect(x: 22, y: 0, width: bounds.width - 28, height: bounds.height), weight: .regular, color: .secondaryLabelColor)
            return
        }
        drawText(item.percentText, in: NSRect(x: 21, y: 0, width: layout.percentWidth, height: bounds.height),
                 weight: .medium, color: QuotaAppearance.color(quotaAppearance.percentTextColor) ?? .labelColor)
        let resetWidth = bounds.width - layout.resetX - 3
        if resetWidth >= layout.dateWidth {
            let reset = resetWidth >= layout.resetWidth ? item.resetText :
                String(item.resetText.split(separator: " ").first ?? Substring(item.resetText))
            drawText(reset, in: NSRect(x: layout.resetX, y: 0, width: resetWidth, height: bounds.height),
                     weight: .regular, color: QuotaAppearance.color(quotaAppearance.resetTextColor) ?? .secondaryLabelColor)
        }
    }
}

final class QuotaController: NSObject, NSApplicationDelegate {
    private enum PlacementStatus: String {
        case waitingForPermission, windowUnavailable, indicatorUnavailable, mainIndicatorUnavailable, obstructed, aligned
    }

    private var panel: NSPanel!
    private var primaryScreenMaxY: CGFloat?
    private var view: QuotaView!
    private var quotaReading = QuotaReading()
    private var displayCache = QuotaDisplayCache()
    private var setupWindow: QuotaSetupWindow?
    private var setupCodexIsActive = false
    private var setupQuotaUnavailable = false
    private var lastRefresh = Date.distantPast
    private lazy var quotaFeed = QuotaFeed { [weak self] value in
        guard let self else { return }
        self.lastRefresh = Date()
        self.quotaReading.update(value, uptime: ProcessInfo.processInfo.systemUptime)
        self.render()
    }
    private var timer: Timer?
    private var positionTimer: Timer?
    private var appearanceTimer: Timer?
    private var backgroundVisibility: BackgroundQuotaVisibility?
    private var appearanceData: Data?
    private let appearanceQueue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.appearance-read", qos: .utility)
    private var appearanceReadInFlight = false
    private let appearanceLog = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "appearance")
    private let placementQueue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.placement", qos: .userInitiated)
    private let composerLocator = ComposerLocator()
    private lazy var composerEvents = ComposerEvents(queue: placementQueue) { [weak self] name, at in
        guard let self else { return }
        // One fresh foreground check for this synchronous callback; later
        // lookup and result application still independently revalidate.
        self.requestPlacement(beforeSchedule: {
            self.placementSignals.record(name, at: at)
            switch name {
            case kAXMainWindowChangedNotification, kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification,
                 kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
                self.windowGeneration &+= 1
                self.horizontalTracking.cancel()
                self.requireApplicationWindow = true
            default: break
            }
        }, invalidatesBackground: true)
    }
    private var placementSignals = ComposerEventBatch()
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
    private var placementPending = false
    private var placementWork: PrecisePlacementTimer?
    private struct PlacementSchedule {
        let created: TimeInterval
        let due: TimeInterval
        let fired: TimeInterval
    }
    private var placementRetry: PlacementScheduledTask?
    private var horizontalTracking = HorizontalTrackingWindow()
    private var quietPositionChecks = 0
    private var provisionalPlacement: DispatchWorkItem?
    private var provisionalFrame = ComposerPlacement.ProvisionalFrame()
    private var provisionalEpoch = UUID()
    private var recoveryDeadline: TimeInterval = 0
    private var lastPresentation = ""
    private var recoveryDelay: TimeInterval = 0.03
    private let preview = CommandLine.arguments.contains("--preview") || (Bundle.main.bundleIdentifier?.hasSuffix(".preview") ?? false)
    private let positionXKey = "overlayPositionX"
    private let positionYKey = "overlayPositionY"
    private let anchorRightKey = "composerAnchorRight"
    private let anchorBottomKey = "composerAnchorBottom"

    var automaticPlacementEnabled: Bool { !preview && AXIsProcessTrusted() }
    var isAutomaticallyAligned: Bool { placementStatus == .aligned }

    @objc func requestPlacementPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @objc func openAppearanceConfig() {
        prepareAppearanceFile()
        NSWorkspace.shared.open(QuotaAppearance.url)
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
            let size = view.layout.panelSize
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
        backgroundVisibility = BackgroundQuotaVisibility(panel: panel)
        view = QuotaView(frame: frame)
        view.controller = self
        view.onPositionChanged = { [weak self] point in self?.savePosition(point) }
        panel.contentView = view
        NotificationCenter.default.addObserver(self, selector: #selector(panelVisibilityChanged),
            name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        prepareAppearanceFile()
        reloadAppearance()
        panel.setFrameOrigin(initialPosition())
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundChanged), name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(backgroundSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        let appearanceTracking = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.requestAppearanceReload() }
        appearanceTracking.tolerance = 0.3
        appearanceTimer = appearanceTracking
        if !preview {
            // Recovery for missed/unsupported AX notifications and permission changes.
            let tracking = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                self?.requireApplicationWindow = true
                self?.requestPlacement()
            }
            tracking.tolerance = 0.5
            positionTimer = tracking
        }
        placementLog.notice("Accessibility authorization at launch: \(AXIsProcessTrusted())")
        if automaticPlacementEnabled,
           let target = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first {
            let events = composerEvents
            let pid = target.processIdentifier
            placementQueue.async { events.observe(pid: pid, elements: []) }
        }
        quotaFeed.start(active: targetIsFrontmost())
        foregroundChanged()
        if !preview, CommandLine.arguments.contains("--show-setup") ||
            QuotaSetupInvitation.consume(arguments: CommandLine.arguments, defaults: .standard) {
            showSetup()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSetup()
        return false
    }

    @objc func showSetup() {
        guard !preview else { return }
        if setupWindow == nil {
            let setup = QuotaSetupWindow()
            setup.requestPermission = { [weak self] in self?.requestPlacementPermission() }
            setup.openCodex = { [weak self] in self?.openCodexForSetup() }
            setup.refreshQuota = { [weak self] in self?.refreshNow() }
            setup.onClose = { [weak self] in self?.setupWindow = nil }
            setupWindow = setup
        }
        updateSetup(showing: true)
        setupWindow?.showWindow(nil)
        if !setupCodexIsActive, !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    }

    private func openCodexForSetup() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: targetBundleID) else {
            setupWindow?.showOpenError()
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            if error != nil { DispatchQueue.main.async { self?.setupWindow?.showOpenError() } }
        }
    }

    private func updateSetup(showing: Bool = false) {
        guard let setupWindow, let window = setupWindow.window else { return }
        if !showing, !window.isKeyWindow, !NSApp.isActive, !setupCodexIsActive {
            if window.isVisible { window.orderOut(nil) }
            return
        }
        setupWindow.update(QuotaSetupStatus(
            trusted: automaticPlacementEnabled, codexActive: setupCodexIsActive,
            aligned: isAutomaticallyAligned, visible: panel.isVisible && panel.occlusionState.contains(.visible),
            obstructed: placementStatus == .obstructed, hasQuota: view.entries.first?.remainingPercent != nil,
            quotaUnavailable: setupQuotaUnavailable || !view.entries.isEmpty))
        if !showing, !window.isVisible { window.orderFrontRegardless() }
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

    private func requestPlacement(beforeSchedule: (() -> Void)? = nil, invalidatesBackground: Bool = false) {
        guard panel != nil else { return }
        if invalidatesBackground { backgroundVisibility?.invalidate() }
        guard targetIsFrontmost() else {
            return
        }
        beforeSchedule?()
        placementRetry?.cancel()
        placementRetry = nil
        recoveryDeadline = ProcessInfo.processInfo.systemUptime + 2
        recoveryDelay = 0.03
        if placementInFlight {
            placementPending = true
            return
        }
        guard placementWork == nil else { return }
        let scheduledAt = ProcessInfo.processInfo.systemUptime
        placementWork = PrecisePlacementTimer(after: 0.008) { [weak self] in
            self?.placementWork = nil
            self?.updatePlacement(schedule: PlacementSchedule(created: scheduledAt, due: scheduledAt + 0.008,
                fired: ProcessInfo.processInfo.systemUptime))
        }
    }

    private func recoverPlacementIfNeeded(_ needed: Bool, searching: Bool, modelHitUnconfirmed: Bool,
                                          modelFollowUpAt: TimeInterval?, controlsMissing: Bool) {
        guard needed, targetIsFrontmost() else { return }
        let scheduledAt = ProcessInfo.processInfo.systemUptime
        guard searching || scheduledAt < recoveryDeadline else { return }
        let delay = recoveryDelay
        let modelRetry = modelHitUnconfirmed
            ? ModelVisibilityRetry.plan(backoff: delay, now: scheduledAt, followUpAt: modelFollowUpAt) : nil
        let retryDelay = modelRetry?.delay ?? delay
        // Rebinding replaced controls uses the same backoff and one pending
        // lookup, without timer coalescing on the first short retries.
        if modelRetry != nil || (controlsMissing && delay <= 0.12) {
            placementRetry = PrecisePlacementTimer(after: retryDelay) { [weak self] in
                guard let self else { return }
                self.placementRetry = nil
                let firedAt = ProcessInfo.processInfo.systemUptime
                if let modelRetry {
                    let phase = modelRetry.followUpAt != nil ? "midpoint" : (modelFollowUpAt != nil ? "follow-up" : "short")
                    self.placementLog.notice("Model visibility retry: delay_ms=\(Int(retryDelay * 1000)) fired_ms=\(Int((firedAt - scheduledAt) * 1000)) at=\(Int(firedAt * 1000)) phase=\(phase)")
                } else {
                    self.placementLog.notice("Composer controls retry: delay_ms=\(Int(retryDelay * 1000)) fired_ms=\(Int((firedAt - scheduledAt) * 1000)) at=\(Int(firedAt * 1000))")
                }
                self.updatePlacement(reason: "recovery", schedule: PlacementSchedule(created: scheduledAt,
                    due: scheduledAt + retryDelay, fired: firedAt), modelFollowUpAt: modelRetry?.followUpAt)
            }
        } else {
            let retry = DispatchWorkItem { [weak self] in
                self?.placementRetry = nil
                self?.updatePlacement(reason: "recovery")
            }
            placementRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
        }
        recoveryDelay = min(0.25, delay * 2)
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
                                 modelFollowUpAt: TimeInterval? = nil) {
        if preview {
            if !panel.isVisible { panel.orderFrontRegardless() }
            return
        }
        guard let app = frontmostTarget("lookup-entry") else {
            horizontalTracking.cancel()
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        guard automaticPlacementEnabled else {
            showManualPlacement(status: .waitingForPermission)
            return
        }
        guard !placementInFlight else { return }
        let pid = foregroundPID(app, context: "lookup-entry")
        if let probePID, probePID != pid { return }
        placementInFlight = true
        let sizes = view.layout.fittingSizes
        let locator = composerLocator
        let events = composerEvents
        let signals = placementSignals
        placementSignals = ComposerEventBatch()
        let generation = windowGeneration
        let checkKnownWindow = ComposerPlacement.shouldCheckKnownWindow(
            requiresApplication: requireApplicationWindow, hasLayoutEvents: signals.count > 0,
            hasPositionProbe: probePID != nil, isRecovery: reason == "recovery")
        requireApplicationWindow = false
        let trigger = signals.count > 0 ? "ax" : reason
        let isWatch = reason == "position-watch"
        let queuedAt = ProcessInfo.processInfo.systemUptime
        let submission = MainDeliveryStamp()
        let submitAt = ProcessInfo.processInfo.systemUptime
        placementQueue.async { [weak self] in
            let beganAt = ProcessInfo.processInfo.systemUptime
            defer { events.recordQueueWork("lookup-total", start: beganAt, end: ProcessInfo.processInfo.systemUptime) }
            let probe = probePID.map { locator.probeRing(pid: $0) }
            let runLookup = probe == nil || probe?.state == .moved || probe?.state == .detached || probe?.state == .revalidate
            let location = runLookup ? locator.locate(pid: pid, sizes: sizes, checkKnownWindow: checkKnownWindow, trigger: trigger) : nil
            let nativeAnchor = locator.hasVisibleTrackingAnchor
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
                    overlayFrame: source.overlayFrame)
            } else { backgroundAnchor = nil }
            let controlsMissing: Bool
            if case .indicatorUnavailable? = location { controlsMissing = locator.canRetryMissingControlsSoon }
            else { controlsMissing = false }
            let searchInProgress = locator.searchInProgress
            let quotaActivity = !isWatch && reason != "reflow-watch" && runLookup && locator.quotaActivity
            let mayDeferRetainedMovement = locator.mayDeferRetainedMovement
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
                      self.view.layout.fittingSizes == sizes,
                      self.windowGeneration == generation,
                      self.measureMainStep("validate-frontmost", {
                          self.frontmostApplication("apply-check").map { self.foregroundPID($0, context: "apply-check") } == pid
                      }) else {
                    self.horizontalTracking.cancel()
                    self.placementPending = false
                    self.requestPlacement()
                    return
                }
                if let location, case .aligned = location, let anchorSampledAt,
                   self.placementSignals.supersedes(sampledAt: anchorSampledAt) {
                    // An in-window layout event does not change windowGeneration.
                    // Do not show its superseded sample for one frame before
                    // processing the pending layout. Hidden/obstructed results
                    // bypass this gate and continue to take effect immediately.
                    outcome = "superseded"
                    self.cancelProvisionalPlacement()
                    self.horizontalTracking.cancel()
                    self.placementPending = false
                    let latest = self.placementSignals.latestLayoutAt ?? anchorSampledAt
                    self.placementLog.notice("Placement superseded: sample_at=\(Int(anchorSampledAt * 1000)) latest_layout=\(Int(latest * 1000)) age_ms=\(Int((deliveredAt - anchorSampledAt) * 1000)); requesting current validated placement")
                    self.requestPlacement()
                    return
                }
                if let location {
                    let previous = (reason == "probe32" || reason == "reflow-watch") ? self.panel.frame : nil
                    self.measureMainStep("apply.total", {
                        self.applyPlacement(location, mayDeferRetainedMovement: mayDeferRetainedMovement)
                    })
                    self.backgroundVisibility?.remember(backgroundAnchor)
                    switch location {
                    case .aligned: outcome = "aligned"
                    case .retainingAlignment: outcome = "retained"
                    case .modelVisibilityUnconfirmed: outcome = "modelVisibilityUnconfirmed"
                    default: outcome = self.placementStatus?.rawValue ?? "unavailable"
                    }
                    if let previous, case .aligned = location, self.panel.frame != previous {
                        self.placementLog.notice("Sidebar reflow follow-up moved the validated panel")
                    }
                } else { outcome = probe?.sample == nil ? "probe-unavailable" : "probe-unchanged" }
                if quotaActivity, Date().timeIntervalSince(self.lastRefresh) >= 2 {
                    self.lastRefresh = Date()
                    self.measureMainStep("quota-refresh", { self.quotaFeed.refresh() })
                }
                self.measureMainStep("schedule-next", {
                    let trackingIsQuick = completedAt - beganAt <= 0.016 && deliveredAt - completedAt <= 0.008
                    if !trackingIsQuick || !nativeAnchor || !self.panel.isVisible {
                        self.horizontalTracking.cancel()
                    }
                    if let location {
                        if case .aligned = location, !needsRecovery {
                            if checkReflow && trackingIsQuick && nativeAnchor && self.panel.isVisible {
                                self.horizontalTracking.arm(at: deliveredAt)
                            }
                        } else { self.horizontalTracking.cancel() }
                    } else if probe?.state != .stationary {
                        self.horizontalTracking.cancel()
                    }
                    if self.placementPending {
                        self.placementPending = false
                        self.requestPlacement()
                    } else if let location {
                        let unsettled: Bool
                        switch location {
                        case .aligned: unsettled = needsRecovery
                        default: unsettled = true
                        }
                        if !unsettled && checkReflow && deliveredAt - queuedAt < 0.032 {
                            self.scheduleRingCheck(pid: pid, after: 0.032, reason: "probe32")
                        } else if !unsettled && nativeAnchor && self.panel.isVisible && trackingIsQuick,
                                  let delay = self.horizontalTracking.nextDelay(at: deliveredAt) {
                            self.scheduleRingCheck(pid: pid, after: delay, reason: "reflow-watch")
                        } else if !unsettled && nativeAnchor && self.panel.isVisible {
                            self.scheduleRingCheck(pid: pid, after: 0.2, reason: "position-watch")
                        } else {
                            if unsettled && isWatch {
                                self.recoveryDeadline = deliveredAt + 2
                                self.recoveryDelay = 0.03
                            }
                            let modelHitUnconfirmed: Bool
                            if case .modelVisibilityUnconfirmed = location { modelHitUnconfirmed = true }
                            else { modelHitUnconfirmed = false }
                            self.recoverPlacementIfNeeded(unsettled, searching: searchInProgress,
                                modelHitUnconfirmed: modelHitUnconfirmed, modelFollowUpAt: modelFollowUpAt,
                                controlsMissing: controlsMissing)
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

    private func applyPlacement(_ location: ComposerLocator.Location, mayDeferRetainedMovement: Bool = false) {
        defer { logPresentation() }
        if case .retainingAlignment(let frame) = location, mayDeferRetainedMovement, panel.isVisible {
            let now = ProcessInfo.processInfo.systemUptime
            let deadline = provisionalFrame.offer(frame, at: now)
            guard provisionalPlacement == nil else { return }
            let token = provisionalEpoch
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.provisionalEpoch == token else { return }
                self.provisionalPlacement = nil
                guard self.automaticPlacementEnabled, self.targetIsFrontmost(),
                      let frame = self.provisionalFrame.consume(at: ProcessInfo.processInfo.systemUptime) else { return }
                self.alignPanel(to: frame)
            }
            provisionalPlacement = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - now), execute: work)
            return
        }
        if case .aligned = location, provisionalPlacement != nil {
            placementLog.notice("Skipped provisional expansion move; confirmed ring is ready")
        }
        cancelProvisionalPlacement()
        switch location {
        case .retainingAlignment(let frame):
            alignPanel(to: frame)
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

    private func cancelProvisionalPlacement() {
        guard provisionalPlacement != nil || provisionalFrame.frame != nil else { return }
        provisionalEpoch = UUID()
        provisionalPlacement?.cancel()
        provisionalPlacement = nil
        provisionalFrame.cancel()
    }

    private func alignPanel(to frame: CGRect) {
        // AX coordinates use the top of the primary display. Keep only the
        // conversion scalar and discard it when the display setup changes.
        if primaryScreenMaxY == nil {
            primaryScreenMaxY = measureMainStep("screen-read", { NSScreen.screens.first?.frame.maxY })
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
    }

    @objc private func panelVisibilityChanged(_ notification: Notification) {
        logPresentation()
        updateSetup()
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
        backgroundVisibility?.invalidate()
        primaryScreenMaxY = nil
        windowGeneration &+= 1
        requireApplicationWindow = true
        horizontalTracking.cancel()
        cancelProvisionalPlacement()
        requestPlacement()
    }

    @objc private func foregroundChanged() {
        primaryScreenMaxY = nil
        windowGeneration &+= 1
        horizontalTracking.cancel()
        requireApplicationWindow = true
        placementSignals = ComposerEventBatch()
        defer { logPresentation() }
        cancelProvisionalPlacement()
        let active = targetIsFrontmost()
        setupCodexIsActive = active
        defer { updateSetup() }
        quotaFeed.setActive(active)
        if active {
            backgroundVisibility?.enterForeground()
            requestPlacement()
            render()
        } else {
            placementRetry?.cancel()
            placementRetry = nil
            if preview { panel.orderOut(nil) }
            else { backgroundVisibility?.enterBackground() }
        }
    }

    @objc private func backgroundSpaceChanged() {
        backgroundVisibility?.invalidate()
        if targetIsFrontmost() { requestPlacement() }
    }

    private func tick() {
        guard targetIsFrontmost() || backgroundVisibility?.isShowing == true else { return }
        render()
    }

    @objc func refreshNow() {
        if quotaReading.snapshot == nil { view.fallbackText = "读取中…" }
        quotaFeed.refresh(forceReconnect: true)
    }

    private func render() {
        mainActivity.measure("callback.render") { renderContents() }
    }

    private func renderContents() {
        guard let view = view else { return }
        let help: String
        switch placementStatus {
        case .aligned: help = "随输入框移动；右键刷新或退出"
        case .windowUnavailable, .indicatorUnavailable: help = "暂未找到输入框旁的圆环；可拖动调整位置"
        default: help = "可拖动调整位置；右键启用自动定位、刷新或退出"
        }
        let now = Date()
        let reading = quotaReading.display(now: now.timeIntervalSince1970, uptime: ProcessInfo.processInfo.systemUptime)
        if case .unavailable = reading { setupQuotaUnavailable = true }
        else { setupQuotaUnavailable = false }
        if case .available(let data, let cached) = reading {
            let display = measureMainStep("render.format", { displayCache.entries(data, now: now) })
            measureMainStep(display.reused ? "render.assign.cached-format" : "render.assign.new-format", {
                view.entries = display.entries
            })
            measureMainStep("render.ax-label", {
                let label = display.entries.map(\.titleText).joined(separator: " | ")
                view.setAccessibilityLabel(cached ? "上次读取的额度，正在重试：" + label : label)
            })
            let updated = measureMainStep("render.date", {
                let clock = DateFormatter()
                clock.dateFormat = "HH:mm:ss"
                return clock.string(from: Date(timeIntervalSince1970: data.fetched_at))
            })
            measureMainStep("render.tooltip", {
                let status = cached ? "上次成功 " + updated + " · 正在重试" : "更新于 " + updated
                view.toolTip = view.entries.map(\.titleText).joined(separator: "\n") + "\n" + status + "\n" + help
            })
        } else {
            measureMainStep("render.entries", { view.entries = [] })
            if case .unavailable = reading { view.fallbackText = "额度不可用" }
            else { view.fallbackText = quotaReading.snapshot != nil ? "等待更新…" : "读取中…" }
            measureMainStep("render.ax-label", { view.setAccessibilityLabel("Codex 额度\(view.fallbackText)") })
            measureMainStep("render.tooltip", { view.toolTip = help })
        }
        updateSetup()
    }

    func applicationWillTerminate(_ notification: Notification) { quotaFeed.stop() }

    @objc func quit() { quotaFeed.stop(); NSApp.terminate(nil) }
}

@main
struct QuotaOverlayApp {
    static func main() {
        let app = NSApplication.shared
        let controller = QuotaController()
        app.delegate = controller
        app.run()
        withExtendedLifetime(controller) {}
    }
}
