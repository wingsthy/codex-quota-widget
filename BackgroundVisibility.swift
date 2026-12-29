import AppKit
import ApplicationServices
import CoreGraphics
import OSLog

enum BackgroundVisibilityPolicy {
    struct Window {
        let number: Int
        let pid: pid_t
        let bounds: CGRect
        let layer: Int
        let alpha: CGFloat
    }
    enum Reason: String { case unavailable, windowMissing, geometryChanged, offscreen, ambiguous, covered }
    enum Decision: Equatable {
        case visible(number: Int, needsOrdering: Bool)
        case screenOverlays(number: Int, needsOrdering: Bool)
        case hidden(Reason)
    }

    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        [a.minX, a.minY, a.width, a.height, b.minX, b.minY, b.width, b.height].allSatisfy(\.isFinite) &&
        abs(a.minX - b.minX) <= 0.5 && abs(a.minY - b.minY) <= 0.5 &&
        abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
    }

    // AX may report the same stale origin for the window and all descendants.
    // An exact match is safe as usual. Translate only a single visible document
    // of the same size, never another window behind a moving/resizing document.
    static func foregroundWindow(pid: pid_t, ax: CGRect, windows: [Window]?) -> CGRect? {
        guard let windows, !ax.isEmpty else { return nil }
        let hosts = windows.filter {
            $0.pid == pid && $0.layer == 0 && $0.alpha > 0 &&
                $0.bounds.width >= 240 && $0.bounds.height >= 150
        }
        if hosts.contains(where: { sameFrame($0.bounds, ax) }) { return ax }
        guard hosts.count == 1, let host = hosts.first,
              sameFrame(host.bounds, CGRect(origin: host.bounds.origin, size: ax.size)) else { return nil }
        return host.bounds
    }

    static func evaluate(windows: [Window]?, pid: pid_t, number: Int?, window: CGRect,
                         region: CGRect, overlayNumber: Int, screens: [CGRect]) -> Decision {
        guard let windows else { return .hidden(.unavailable) }
        guard !region.isEmpty, window.contains(region), screens.contains(where: { $0.contains(region) }) else {
            return .hidden(.offscreen)
        }
        let candidates = windows.indices.filter {
            let item = windows[$0]
            return item.pid == pid && item.layer == 0 && item.alpha > 0 &&
                (number.map { item.number == $0 } ?? sameFrame(item.bounds, window))
        }
        guard !candidates.isEmpty else { return .hidden(.windowMissing) }
        guard candidates.count == 1, let index = candidates.first else { return .hidden(.ambiguous) }
        let target = windows[index]
        guard sameFrame(target.bounds, window) else { return .hidden(.geometryChanged) }
        let overlayIndex = windows.firstIndex { $0.number == overlayNumber }
        // WindowServer may leave transparent host toolbars or windows on another
        // display between us and the host. Only relative order matters here;
        // the independent blocker and exposure checks still protect the region.
        let needsOrdering = overlayIndex.map { $0 >= index } ?? true
        let blockers = windows[..<index].filter {
            $0.number != overlayNumber && $0.alpha > 0 && $0.bounds.intersects(region)
        }
        guard !blockers.isEmpty else { return .visible(number: target.number, needsOrdering: needsOrdering) }
        // Full-screen click-through overlays (for example desktop watermarks)
        // have rectangular bounds but may not actually cover the quota region.
        // Never exempt a normal-level window or a smaller floating panel.
        guard blockers.allSatisfy({ $0.layer > 0 && $0.bounds.contains(window) }) else {
            return .hidden(.covered)
        }
        return .screenOverlays(number: target.number, needsOrdering: needsOrdering)
    }

    // An AX resize can arrive while the placement queue is waiting on the
    // renderer. This independent, hide-only check requires the exact host.
    static func outsideLiveWindow(pid: pid_t, number: Int, region: CGRect, windows: [Window]?) -> Bool {
        guard let host = windows?.first(where: { $0.number == number && $0.pid == pid }),
              host.layer == 0, host.alpha > 0, !host.bounds.isEmpty, !region.isEmpty else { return false }
        return !host.bounds.contains(region)
    }

    static func readWindows(ownedBy owner: pid_t? = nil, number: CGWindowID? = nil) -> [Window]? {
        let options: CGWindowListOption = number == nil ? [.optionOnScreenOnly, .excludeDesktopElements] : .optionIncludingWindow
        guard let items = CGWindowListCopyWindowInfo(options, number ?? kCGNullWindowID) as? [[String: Any]] else { return nil }
        var result: [Window] = []
        for item in items {
            guard let pid = item[kCGWindowOwnerPID as String] as? Int32 else { return nil }
            if let owner, owner != pid { continue }
            guard let number = item[kCGWindowNumber as String] as? Int,
                  let layer = item[kCGWindowLayer as String] as? Int,
                  let alpha = item[kCGWindowAlpha as String] as? CGFloat,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  [rect.minX, rect.minY, rect.width, rect.height, alpha].allSatisfy(\.isFinite) else { return nil }
            result.append(Window(number: number, pid: pid, bounds: rect, layer: layer, alpha: alpha))
        }
        return result
    }

    // Format only the already-read snapshot; never ask WindowServer again for
    // diagnostics. No titles, application names or AX content are collected.
    static func orderDiagnostic(windows: [Window]?, target: Int, overlay: Int, region: CGRect) -> String {
        guard let windows else { return "snapshot=unavailable" }
        let targetIndex = windows.firstIndex { $0.number == target }
        let overlayIndex = windows.firstIndex { $0.number == overlay }
        func item(_ index: Int?) -> String {
            guard let index else { return "missing" }
            let w = windows[index]
            return "id:\(w.number),index:\(index),pid:\(w.pid),layer:\(w.layer),alpha:\(w.alpha),intersects:\(w.bounds.intersects(region))"
        }
        var between: [Window] = []
        if let targetIndex, let overlayIndex {
            let low = min(targetIndex, overlayIndex), high = max(targetIndex, overlayIndex)
            between = Array(windows[(low + 1)..<high])
        }
        let entries = between.prefix(8).map {
            "id:\($0.number),pid:\($0.pid),layer:\($0.layer),alpha:\($0.alpha),intersects:\($0.bounds.intersects(region))"
        }.joined(separator: ";")
        return "host=[\(item(targetIndex))] panel=[\(item(overlayIndex))] between_count=\(between.count) between_zero_alpha=\(between.filter { $0.alpha == 0 }.count) between_intersects=\(between.filter { $0.alpha > 0 && $0.bounds.intersects(region) }.count) between=[\(entries)]"
    }
}

enum BackgroundExposureProbe {
    // These AppKit queries run on the main thread, only for ambiguous screen
    // overlays. They neither capture pixels nor send mouse/keyboard events.
    static func confirms(target: Int, overlay: Int, region: CGRect, primaryTop: CGFloat,
                         hit: (NSPoint, Int) -> Int = {
                             NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: $1)
                         }) -> Bool {
        precondition(Thread.isMainThread)
        let started = ProcessInfo.processInfo.systemUptime
        let xs = [region.minX + 1, region.midX, region.maxX - 1]
        let ys = [region.minY + 1, region.midY, region.maxY - 1]
        for y in ys {
            for x in xs {
                guard ProcessInfo.processInfo.systemUptime - started < 0.004 else { return false }
                let point = NSPoint(x: x, y: primaryTop - y)
                let top = hit(point, 0)
                let underlying = top == overlay ? hit(point, overlay) : top
                guard underlying == target else { return false }
            }
        }
        return ProcessInfo.processInfo.systemUptime - started < 0.004
    }
}

struct BackgroundVisibilityBudget {
    private var disabled = false
    mutating func accept(milliseconds: Double) -> Bool {
        if !milliseconds.isFinite || milliseconds >= 12 { disabled = true }
        return !disabled
    }
}

// A lease can only originate from a fresh, fully validated foreground alignment.
// It never moves the panel. AX events revoke it instead of searching in background.
struct BackgroundVisibilityAnchor {
    let pid: pid_t
    let window: AXUIElement
    let editor: AXUIElement
    let indicator: AXUIElement
    let windowFrame: CGRect
    let editorFrame: CGRect
    let indicatorFrame: CGRect
    let overlayFrame: CGRect
    let screenWindowFrame: CGRect

    // AX verification below must compare raw AX frames. Only WindowServer
    // ordering/coverage and the panel itself use the corrected screen origin.
    var screenRegion: CGRect {
        overlayFrame.union(indicatorFrame).insetBy(dx: -2, dy: -2)
            .offsetBy(dx: screenWindowFrame.minX - windowFrame.minX,
                      dy: screenWindowFrame.minY - windowFrame.minY)
    }

    func verify(cancelled: () -> Bool) -> Bool {
        for (node, expected, isWindow) in [(window, windowFrame, true),
                                          (editor, editorFrame, false), (indicator, indicatorFrame, false)] {
            guard !cancelled() else { return false }
            let attrs = [kAXPositionAttribute, kAXSizeAttribute] + (isWindow ? [kAXMinimizedAttribute] : [])
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, attrs as CFArray, [], &values) == .success,
                  let items = values as? [AnyObject], items.count == attrs.count,
                  CFGetTypeID(items[0]) == AXValueGetTypeID(), CFGetTypeID(items[1]) == AXValueGetTypeID()
            else { return false }
            var position = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(items[0] as! AXValue, .cgPoint, &position),
                  AXValueGetValue(items[1] as! AXValue, .cgSize, &size),
                  BackgroundVisibilityPolicy.sameFrame(CGRect(origin: position, size: size), expected),
                  !isWindow || (items[2] as? Bool) == false else { return false }
        }
        return !cancelled()
    }
}

private final class BackgroundCheckCancellation {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

final class BackgroundQuotaVisibility {
    private weak var panel: NSPanel?
    private let onConfirmation: () -> Void
    private let queue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.background-visibility",
                                      qos: .utility)
    private let log = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "placement")
    private var anchor: BackgroundVisibilityAnchor?
    private var app: NSRunningApplication?
    private var timer: Timer?
    private var cancellation: BackgroundCheckCancellation?
    private var epoch = UUID()
    private var active = false
    private var inFlight = false
    private var verified = false
    private var windowNumber: Int?
    private var orderRequested = false
    private var screens: [CGRect] = []
    private var primaryTop: CGFloat = 0
    private var budget = BackgroundVisibilityBudget()
    private var lastState = ""
    private var checks = 0
    private var totalMS: Double = 0
    private var maximumMS: Double = 0

    init(panel: NSPanel, onConfirmation: @escaping () -> Void) {
        self.panel = panel
        self.onConfirmation = onConfirmation
    }
    var isShowing: Bool { active && panel?.isVisible == true }
    var hasVerifiedAnchor: Bool { active && verified && anchor != nil }

    func remember(_ anchor: BackgroundVisibilityAnchor?) {
        precondition(Thread.isMainThread)
        self.anchor = anchor
    }

    func enterForeground() {
        precondition(Thread.isMainThread)
        let wasActive = active
        stop()
        if wasActive {
            panel?.level = .floating
            log.notice("Background visibility stopped: checks=\(self.checks) query_total_ms=\(self.totalMS) query_max_ms=\(self.maximumMS); foreground placement resumes")
        }
    }

    func enterBackground() {
        precondition(Thread.isMainThread)
        stop()
        active = true
        // Normal level lets WindowServer keep other apps above us during the
        // bounded 500ms visibility interval; no always-on-top background panel.
        panel?.level = .normal
        guard anchor != nil, let primary = NSScreen.screens.first else {
            fallback("no-foreground-lease"); return
        }
        screens = NSScreen.screens.map {
            CGRect(x: $0.frame.minX, y: primary.frame.maxY - $0.frame.maxY,
                   width: $0.frame.width, height: $0.frame.height)
        }
        primaryTop = primary.frame.maxY
        budget = BackgroundVisibilityBudget()
        verified = false
        windowNumber = nil
        orderRequested = false
        checks = 0
        totalMS = 0
        maximumMS = 0
        timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.check() }
        timer?.tolerance = 0.1
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        check()
    }

    // Called for every Codex accessibility event, and for display/Space changes.
    // No background relocalization is attempted.
    func invalidate() {
        precondition(Thread.isMainThread)
        anchor = nil
        if active { fallback("layout-or-space-change") }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        cancellation?.cancel()
        cancellation = nil
        epoch = UUID()
        active = false
        // The executing job retains its slot until completion, even after a
        // foreground/background transition. No second worker can be queued.
    }

    private func fallback(_ reason: String) {
        timer?.invalidate()
        timer = nil
        cancellation?.cancel()
        panel?.orderOut(nil)
        report("fallback-" + reason)
    }

    private func report(_ state: String) {
        guard lastState != state else { return }
        lastState = state
        log.notice("Background visibility: state=\(state) checks=\(self.checks) query_total_ms=\(self.totalMS) query_max_ms=\(self.maximumMS)")
    }

    private func check() {
        guard active, !inFlight, let anchor, let panel else { return }
        guard AXIsProcessTrusted(), let current = NSRunningApplication(processIdentifier: anchor.pid),
              !current.isTerminated, !current.isHidden else {
            fallback("app-unavailable"); return
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != anchor.pid else { return }
        app = current
        let token = epoch
        let cancel = BackgroundCheckCancellation()
        cancellation = cancel
        let needsVerification = !verified
        let number = windowNumber
        let overlayNumber = panel.windowNumber
        let screens = screens
        inFlight = true
        queue.async { [weak self] in
            let result = autoreleasepool { () -> (BackgroundVisibilityPolicy.Decision, Double, Bool, TimeInterval, String?) in
                let start = ProcessInfo.processInfo.systemUptime
                guard !cancel.isCancelled else { return (.hidden(.unavailable), 0, false, start, nil) }
                let windows = BackgroundVisibilityPolicy.readWindows()
                let duration = (ProcessInfo.processInfo.systemUptime - start) * 1000
                let region = anchor.screenRegion
                let decision = BackgroundVisibilityPolicy.evaluate(windows: windows, pid: anchor.pid,
                    number: number, window: anchor.screenWindowFrame, region: region,
                    overlayNumber: overlayNumber, screens: screens)
                // Covered windows need no AX calls. A visible lease is verified
                // once, using three fixed geometry reads with a total budget.
                var geometryOK = !needsVerification
                let potentiallyVisible: Bool
                switch decision {
                case .visible, .screenOverlays: potentiallyVisible = true
                case .hidden: potentiallyVisible = false
                }
                if potentiallyVisible, needsVerification, duration < 12, !cancel.isCancelled {
                    let axStart = ProcessInfo.processInfo.systemUptime
                    geometryOK = anchor.verify { cancel.isCancelled ||
                        ProcessInfo.processInfo.systemUptime - axStart > 0.020 }
                    geometryOK = geometryOK && ProcessInfo.processInfo.systemUptime - axStart < 0.020
                }
                let detail: String?
                switch decision {
                case .visible(let host, true), .screenOverlays(let host, true):
                    detail = BackgroundVisibilityPolicy.orderDiagnostic(windows: windows, target: host,
                                                                        overlay: overlayNumber, region: region)
                default: detail = nil
                }
                return (decision, duration, geometryOK, start, detail)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                guard self.active, self.epoch == token, !cancel.isCancelled else { return }
                self.checks += 1
                self.totalMS += result.1
                self.maximumMS = max(self.maximumMS, result.1)
                guard self.budget.accept(milliseconds: result.1) else { self.fallback("query-budget"); return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier != anchor.pid,
                      self.app?.isHidden == false, AXIsProcessTrusted() else {
                    self.fallback("state-changed"); return
                }
                guard ProcessInfo.processInfo.systemUptime - result.3 < 0.080 else {
                    self.fallback("stale-check"); return
                }
                func show(number: Int, needsOrdering: Bool, screenOverlay: Bool) {
                    guard result.2 else { self.fallback("anchor-unconfirmed"); return }
                    let wasVerified = self.verified
                    self.verified = true
                    self.windowNumber = number
                    if !panel.isVisible || needsOrdering {
                        guard !self.orderRequested || !panel.isVisible else {
                            if let detail = result.4 {
                                self.log.notice("Background window order: action=unconfirmed check=\(self.checks) \(detail)")
                            }
                            self.fallback("ordering-unconfirmed"); return
                        }
                        if let detail = result.4 {
                            self.log.notice("Background window order: action=request check=\(self.checks) \(detail)")
                        }
                        self.orderRequested = true
                        panel.order(.above, relativeTo: number)
                    } else {
                        self.orderRequested = false
                    }
                    if screenOverlay && !needsOrdering && !panel.occlusionState.contains(.visible) {
                        self.fallback("screen-overlay-occluded"); return
                    }
                    self.report(panel.isVisible ? (screenOverlay ? "visible-screen-overlay-verified" : "visible") :
                                                    "fallback-ordering")
                    if !wasVerified && panel.isVisible { self.onConfirmation() }
                }
                switch result.0 {
                case .visible(let number, let needsOrdering):
                    show(number: number, needsOrdering: needsOrdering, screenOverlay: false)
                case .screenOverlays(let number, let needsOrdering):
                    let region = anchor.screenRegion
                    let probeStart = ProcessInfo.processInfo.systemUptime
                    let confirmed = BackgroundExposureProbe.confirms(target: number, overlay: overlayNumber,
                        region: region, primaryTop: self.primaryTop)
                    guard ProcessInfo.processInfo.systemUptime - probeStart < 0.004 else {
                        self.fallback("exposure-budget"); return
                    }
                    guard confirmed else {
                        panel.orderOut(nil)
                        self.verified = false
                        self.orderRequested = false
                        self.report("screen-overlay-unconfirmed"); return
                    }
                    show(number: number, needsOrdering: needsOrdering, screenOverlay: true)
                case .hidden(.covered):
                    self.verified = false
                    self.orderRequested = false
                    panel.orderOut(nil)
                    self.report("covered")
                case .hidden(let reason):
                    self.fallback(reason.rawValue)
                }
            }
        }
    }
}
