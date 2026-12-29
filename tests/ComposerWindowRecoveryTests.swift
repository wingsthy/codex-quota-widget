import AppKit
import ApplicationServices

private func fail(_ detail: String) -> Never {
    fputs("ComposerWindowRecoveryTests: " + detail + "\n", stderr)
    exit(EXIT_FAILURE)
}

private func require(_ condition: @autoclosure () -> Bool, _ detail: @autoclosure () -> String = "Fixture check failed") {
    if !condition() { fail(detail()) }
}

private final class FixtureWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class FixtureGap: NSView {
    var omitHit = false
    var accessibilityHit: AnyObject?
    var onHit: (() -> Void)?
    var onSample: (() -> Void)?
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        // An in-process AX hit can run on the lookup queue. Perform the
        // fixture's view mutations on the main thread before the next AX read.
        if Thread.isMainThread { return sample() }
        return DispatchQueue.main.sync { self.sample() }
    }

    private func sample() -> Any? {
        precondition(Thread.isMainThread)
        onSample?()
        let action = onHit
        onHit = nil
        action?()
        if omitHit { return nil }
        return accessibilityHit as Any? ?? self
    }
}

// Exercises the real AX locator and retry scheduler with owned AppKit windows.
// This deliberately does not open Codex, observe its events or request access.
private final class ComposerWindowFixture {
    enum LateLayout: String { case notification, noNotification }
    private static let overlaySize = CGSize(width: 98, height: 23)
    private let content = NSView(frame: NSRect(x: 0, y: 0, width: 550, height: 300))
    private let composer = NSView(frame: NSRect(x: 0, y: 45, width: 550, height: 150))
    private let host: FixtureWindow
    private let panel = NSPanel(contentRect: NSRect(origin: .zero, size: overlaySize),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    // Simulate WindowServer moving the entire window while AX continues
    // reporting a coherent but displaced window, editor and native ring.
    private var serverOffset: CGPoint? = .zero
    private var serverReads = 0
    private var onUnconfirmedWindow: (() -> Void)?
    private var afterWindowSnapshot: (() -> Void)?
    private lazy var locator = ComposerLocator { [unowned self] _, frame in
        serverReads += 1
        if let change = afterWindowSnapshot {
            afterWindowSnapshot = nil
            DispatchQueue.main.sync(execute: change)
        }
        if let change = onUnconfirmedWindow {
            onUnconfirmedWindow = nil
            DispatchQueue.main.sync(execute: change)
            return nil
        }
        return serverOffset.map { frame.offsetBy(dx: $0.x, dy: $0.y) }
    }
    private let lookupQueue = DispatchQueue(label: "quota.fixture.ax", qos: .userInitiated)
    private var openMenus = ComposerMenuState()
    private lazy var events = ComposerEvents(queue: lookupQueue) { [weak self] event, at, element in
        guard let self else { return }
        if event == kAXMenuOpenedNotification { self.openMenus.opened(element) }
        if event == kAXMenuClosedNotification { self.openMenus.closed(element) }
        guard event == kAXLayoutChangedNotification, self.waitingForLayout else { return }
        self.waitingForLayout = false
        self.lateWake = "ax"
        self.retry?.cancel()
        self.retry = nil
        self.recovery.reset(at: at)
        self.lookup(trigger: "ax", watchLayout: true)
    }
    private let screenTop: CGFloat
    private let presentsOverlay: Bool
    private var recovery = PlacementRecoverySchedule()
    private var retry: PlacementScheduledTask?
    private var reveal: PrecisePlacementTimer?
    private var anchorVisibleAt: TimeInterval?
    private var alignedAt: TimeInterval?
    private var lastResult = ""
    private var missingPasses = 0
    private var rounds = 0
    private var anchor: NSButton?
    private var lateAnchor: (title: String, x: CGFloat, delay: TimeInterval)?
    private var waitingForLayout = false
    private var lateWake: String?
    private var skippedFallbacks = 0
    private var reading = false
    private var sidebarCheckCompleted = false

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(screen: NSScreen, presentsOverlay: Bool = true) {
        screenTop = screen.frame.maxY
        self.presentsOverlay = presentsOverlay
        let origin = NSPoint(x: screen.visibleFrame.midX - 250, y: screen.visibleFrame.midY - 150)
        host = FixtureWindow(contentRect: NSRect(origin: origin, size: content.frame.size),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        host.title = "Quota composer test window"
        host.hidesOnDeactivate = false
        host.level = .floating
        host.contentView = content
        composer.setAccessibilityElement(true)
        composer.setAccessibilityRole(.group)
        content.addSubview(composer)
        let editor = NSTextView(frame: NSRect(x: 30, y: 55, width: 465, height: 70))
        editor.setAccessibilityLabel("Work with Codex")
        composer.addSubview(editor)
        host.makeKeyAndOrderFront(nil)
        host.makeMain()
        host.orderFrontRegardless()
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.backgroundColor = .systemGreen
    }

    func close() {
        retry?.cancel()
        reveal?.cancel()
        panel.orderOut(nil)
        host.orderOut(nil)
    }

    func testRecovery(model: Bool, x: CGFloat, lateLayout: LateLayout? = nil, revealDelay: TimeInterval = 0.12) {
        panel.orderOut(nil)
        anchor?.removeFromSuperview()
        anchor = nil
        anchorVisibleAt = nil
        alignedAt = nil
        lastResult = ""
        missingPasses = 0
        rounds = 0
        let title = model ? "GPT-6.1 Sol" : "Context usage: 32%"
        lateAnchor = lateLayout != nil ? (title, x, revealDelay) : nil
        waitingForLayout = false
        lateWake = nil
        skippedFallbacks = 0
        let periodicTimer = lateLayout == .noNotification ? PlacementRecoverySchedule.scheduleFallback { [self] in
            if recovery.coversFallback(hasPlacementWork: retry != nil || reading) {
                skippedFallbacks += 1
                return
            }
            require(!reading, "Fallback must not queue a second lookup")
            waitingForLayout = false
            lateWake = "periodic"
            recovery.reset(at: uptime)
            lookup(trigger: "periodic")
        } : nil
        defer {
            periodicTimer?.invalidate()
            if lateLayout == .notification { events.suspend() }
        }
        let startedAt = uptime
        recovery.reset(at: startedAt)
        // The silent scenario deliberately disconnects AX notifications. AppKit
        // may otherwise emit an implicit event when an anchor is inserted.
        lookup(trigger: "request", watchLayout: lateLayout == .notification)
        while missingPasses == 0 && uptime - startedAt < 2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        require(missingPasses > 0 && !panel.isVisible, "The missing anchor must be observed before restoring it")
        if lateLayout == nil {
            reveal = PrecisePlacementTimer(after: 0.12) { [self] in showAnchor(title: title, x: x) }
        }
        var visibleAt: TimeInterval?
        let revealDeadline = uptime + (lateLayout != nil ? 3 + revealDelay : 0.5)
        while uptime < (anchorVisibleAt.map { $0 + 2 } ?? revealDeadline) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            if alignedAt != nil && panelIsOnScreen() {
                visibleAt = uptime
                break
            }
        }
        let expectedAnchor = model ? "model-button" : "native-ring"
        guard let revealedAt = anchorVisibleAt else {
            fail("The fixture never exposed the \(expectedAnchor): \(lastResult)")
        }
        guard let alignedAt, let visibleAt else {
            fail("Overlay remained invisible for 2 seconds after \(expectedAnchor) was exposed. reads=\(rounds) aligned=\(alignedAt != nil) \(lastResult)")
        }
        require(lastResult.contains("anchor=\(expectedAnchor) fresh_anchor=true"), lastResult)
        require(visibleAt - revealedAt <= 2, "The overlay must be on screen within 2 seconds of the anchor")
        if let lateLayout {
            let expectedWake = lateLayout == .notification ? "ax" : "anchor-watch"
            require(revealedAt - startedAt >= 2 && lateWake == expectedWake,
                         "Expected \(expectedWake) after the short recovery window, got \(lateWake ?? "none") after \(Int((revealedAt - startedAt) * 1000)) ms")
            if revealDelay >= 3.25 {
                require(skippedFallbacks == 1, "The periodic timer must not reset an active anchor watch")
            }
        }
        requireOverlayAligned()
        print("Composer recovery: \(expectedAnchor) late=\(lateLayout?.rawValue ?? "false") wake=\(lateWake ?? "recovery") reads=\(rounds) missing=\(missingPasses) coalesced_periodic=\(skippedFallbacks) lookup_ms=\(Int((alignedAt - revealedAt) * 1000)) visible_ms=\(Int((visibleAt - revealedAt) * 1000))")
    }

    private func showAnchor(title: String, x: CGFloat) {
        let button = NSButton(title: title, target: nil, action: nil)
        button.frame = NSRect(x: x, y: 19, width: 80, height: 24)
        // Include display and WindowServer checks in the measurement.
        let beforeReveal = uptime
        composer.addSubview(button)
        content.displayIfNeeded()
        let frame = host.convertToScreen(composer.convert(button.frame, to: nil))
        let hit = NSWindow.windowNumber(at: NSPoint(x: frame.midX, y: frame.midY), belowWindowWithWindowNumber: 0)
        require(!button.isHiddenOrHasHiddenAncestor && hit == host.windowNumber,
                     "The restored control must be exposed in the fixture window")
        anchor = button
        anchorVisibleAt = beforeReveal
    }

    private func panelIsOnScreen() -> Bool {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        return panel.isVisible && NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == panel.windowNumber
    }

    private func requireOverlayAligned() {
        guard let anchor else { fail("The restored control is missing") }
        let frame = host.convertToScreen(composer.convert(anchor.frame, to: nil))
        require(abs(frame.minX - panel.frame.maxX - 8) <= 1 && abs(frame.midY - panel.frame.midY) <= 1,
                "The panel must attach to the restored control at its current position")
    }

    enum DriftCase: String, CaseIterable { case model, ring, editorFirst, blocked }

    func testCrossDisplay() {
        guard let primary = NSScreen.screens.first,
              let external = NSScreen.screens.dropFirst().first(where: {
                  $0.visibleFrame.width > host.frame.width && $0.visibleFrame.height > host.frame.height
              }) else { print("SKIP cross-display fixture requires a second display"); return }
        host.level = .normal
        host.orderFrontRegardless()
        testRecovery(model: false, x: 420)
        let pid = getpid()
        let number = host.windowNumber
        let live = ComposerLocator { pid, frame in
            BackgroundVisibilityPolicy.foregroundWindow(pid: pid, ax: frame,
                windows: BackgroundVisibilityPolicy.readWindows(ownedBy: pid))
        }
        for screen in [external, primary, external, primary] {
            let old = CGRect(x: panel.frame.minX, y: screenTop - panel.frame.maxY,
                             width: panel.frame.width, height: panel.frame.height)
            let start = uptime
            host.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - host.frame.width / 2,
                                        y: screen.visibleFrame.midY - host.frame.height / 2))
            // AppKit queues the transaction. Start checking the AXMoved path
            // only when WindowServer publishes the new frame of this host.
            var windows: [BackgroundVisibilityPolicy.Window]?
            let expected = CGRect(x: host.frame.minX, y: screenTop - host.frame.maxY,
                                  width: host.frame.width, height: host.frame.height)
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                windows = BackgroundVisibilityPolicy.readWindows(ownedBy: pid, number: CGWindowID(number))
            } while windows?.first.map({ BackgroundVisibilityPolicy.sameFrame($0.bounds, expected) }) != true && uptime - start < 0.5
            require(BackgroundVisibilityPolicy.outsideLiveWindow(pid: pid, number: number, region: old,
                    windows: windows), "The old panel must be rejected after moving to another display")
            panel.orderOut(nil)
            sidebarCheckCompleted = false
            lookupQueue.async { [self] in
                let result = live.locateForPresentation(pid: pid, sizes: [Self.overlaySize], trigger: "ax",
                                                        windowGeometryNotified: true)
                DispatchQueue.main.async { [self] in
                    guard case .aligned(let frame) = result else { fail("Cross-display lookup failed: \(result)") }
                    let target = NSRect(x: frame.minX, y: screenTop - frame.maxY, width: frame.width, height: frame.height)
                    require(screen.frame.contains(target) && self.host.frame.contains(target), "Wrong display or host")
                    panel.setFrame(target, display: true)
                    panel.orderFrontRegardless()
                    sidebarCheckCompleted = true
                }
            }
            while uptime - start < 2 && (!sidebarCheckCompleted || !panelIsOnScreen()) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            require(sidebarCheckCompleted && panelIsOnScreen(), "Panel not visible after crossing displays")
            requireOverlayAligned()
            print("Cross-display verified, elapsed_ms=\(Int((uptime - start) * 1000))")
        }
    }

    func testWindowOrigin() {
        testRecovery(model: false, x: 420)
        requireOverlayAligned()
        let raw = CGRect(x: panel.frame.minX, y: screenTop - panel.frame.maxY,
                         width: panel.frame.width, height: panel.frame.height)
        panel.orderOut(nil)
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            // A current AX move and a lagging WindowServer snapshot must
            // never place a panel on the previous, disjoint display.
            serverOffset = CGPoint(x: 0, y: -1400)
            let stale = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize],
                                                      trigger: "ax", windowGeometryNotified: true)
            if case .aligned = stale { fail("Disjoint host committed during a move") }
            require(locator.backgroundSnapshot == nil)
            let unresolved = locator.locate(pid: getpid(), sizes: [Self.overlaySize], checkKnownWindow: true, trigger: "recovery")
            if case .aligned = unresolved { fail("Recovery reused the disjoint display") }
            let shifts: [CGPoint?] = [CGPoint(x: -347, y: 42), nil, CGPoint(x: 95, y: -70), .zero]
            for shift in shifts {
                serverOffset = shift
                let result = locator.locate(pid: getpid(), sizes: [Self.overlaySize],
                                            checkKnownWindow: true, trigger: "recovery")
                if let shift {
                    let expected = raw.offsetBy(dx: shift.x, dy: shift.y)
                    guard case .aligned(let bar) = result, !ComposerPlacement.frameNeedsUpdate(from: bar, to: expected)
                    else { fail("Expected a fresh screen offset \(shift), got \(result) for AX bar \(raw)") }
                    let reads = serverReads
                    require(locator.probeRing(pid: getpid()).state == .stationary)
                    require(serverReads == reads, "A stationary position watch must not enumerate windows")
                } else {
                    guard case .indicatorUnavailable = result, locator.backgroundSnapshot == nil else {
                        fail("Unverified host must not reuse a previous correction or leave a background lease")
                    }
                }
            }
            serverOffset = nil
            for (trigger, expectedReads) in [("recovery", 1), ("anchor-watch", 1), ("ax", 2), ("ax", 1)] {
                let reads = serverReads
                let result = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], trigger: trigger)
                guard case .indicatorUnavailable = result, locator.backgroundSnapshot == nil else {
                    fail("A missing window after a recheck must leave no usable position")
                }
                require(serverReads - reads == expectedReads, "Unexpected window checks for \(trigger)")
            }
            DispatchQueue.main.async { self.sidebarCheckCompleted = true }
        }
        let end = uptime + 2
        while !sidebarCheckCompleted && uptime < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        require(sidebarCheckCompleted, "Window origin lookup timed out")
        print("Composer window origin: translated, unconfirmed, moved again, restored")
    }

    // No AX events here. Exercise the same retry schedule as a foreground
    // window whose entire composer is temporarily absent from the AX tree.
    func testSilentEditorReturn() {
        testRecovery(model: false, x: 420)
        panel.orderOut(nil)
        host.makeFirstResponder(nil)
        composer.removeFromSuperview()
        anchor?.removeFromSuperview()
        anchor = nil
        anchorVisibleAt = nil
        alignedAt = nil
        let started = uptime
        recovery.reset(at: started)
        lookup(trigger: "request")
        reveal = PrecisePlacementTimer(after: 2.55) { [self] in
            require(!panel.isVisible && alignedAt == nil, "Missing editor must never reuse the previous frame")
            content.addSubview(composer)
            showAnchor(title: "Context usage: 32%", x: 360)
        }
        while uptime < started + 4.55 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            if let appeared = anchorVisibleAt, alignedAt != nil, panelIsOnScreen() {
                requireOverlayAligned()
                require(uptime - appeared < 2, "Late editor missed its deadline")
                print("Silent editor restored in \(Int((uptime - appeared) * 1000)) ms")
                return
            }
        }
        fail("Silent editor not restored within 2s: \(lastResult)")
    }

    func testShrinkWhileReading() {
        testRecovery(model: false, x: 420)
        let old = CGRect(x: panel.frame.minX, y: screenTop - panel.frame.maxY,
                         width: panel.frame.width, height: panel.frame.height)
        host.setContentSize(CGSize(width: 300, height: 245))
        composer.frame.size.width = 300
        composer.subviews.first(where: { $0 is NSTextView })!.frame.size.width = 240
        anchor!.frame.origin.x = 205
        let gap = FixtureGap(frame: NSRect(x: 90, y: 14, width: 110, height: 36))
        gap.setAccessibilityElement(true)
        gap.setAccessibilityRole(.group)
        var invalidated = false
        gap.onHit = {
            require(invalidated, "Old bar still visible outside the smaller host during clearance")
        }
        composer.addSubview(gap)
        composer.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let result = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], trigger: "ax",
                onShrink: { [self] window in
                    DispatchQueue.main.async { [self] in
                        if !window.contains(old) {
                            self.panel.orderOut(nil)
                            invalidated = true
                        }
                    }
                })
            DispatchQueue.main.async { [self] in
                guard case .aligned(let frame) = result, gap.onHit == nil, invalidated else {
                    fail("Expected early invalidation and a new verified position, got \(result)")
                }
                let target = CGRect(x: frame.minX, y: self.screenTop - frame.maxY, width: frame.width, height: frame.height)
                require(self.host.frame.contains(target), "New bar must fit within the resized host")
                self.panel.setFrame(target, display: true)
                self.panel.orderFrontRegardless()
                self.requireOverlayAligned()
                self.sidebarCheckCompleted = true
            }
        }
        let deadline = uptime + 2
        while !sidebarCheckCompleted && uptime < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        require(sidebarCheckCompleted, "Window shrink timed out")
        print("Off-window bar hidden before clearance. Fresh position inside host")
    }

    func testResizeDuringDelivery(firstEvent: Bool = false, move: Bool = false) {
        testRecovery(model: false, x: 420)
        let size = host.contentRect(forFrameRect: host.frame).size
        if !firstEvent { host.setContentSize(CGSize(width: size.width + 20, height: size.height)) }
        afterWindowSnapshot = { [host] in
            if move { host.setFrameOrigin(NSPoint(x: host.frame.minX + 90, y: host.frame.minY - 30)) }
            else { host.setContentSize(CGSize(width: 280, height: size.height)) }
        }
        var batch = ComposerEventBatch()
        batch.record(move ? kAXMovedNotification : kAXResizedNotification, at: uptime)
        let notified = batch.windowGeometryNotified
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let result = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], trigger: "ax",
                                                       windowGeometryNotified: notified)
            let leased = locator.backgroundSnapshot != nil
            DispatchQueue.main.async { [self] in
                require(afterWindowSnapshot == nil, "Resize was not triggered")
                if case .aligned(let bar) = result {
                    require(move, "Window shrank during final validation but presented \(result)")
                    let current = self.host.convertToScreen(self.composer.convert(self.anchor!.frame, to: nil))
                    require(abs(bar.maxX + 8 - current.minX) <= 1, "Committed the previous window origin during a move")
                } else {
                    require(!leased, "A stale window must not leave a background position")
                }
                sidebarCheckCompleted = true
            }
        }
        let deadline = uptime + 2
        while !sidebarCheckCompleted && uptime < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        require(sidebarCheckCompleted, "Window delivery check timed out")
        print("Window geometry changed during verification. Stale target rejected")
    }

    // Simulate two consecutive size changes between AX and WindowServer.
    // Both controls remain live, but neither first target may be committed.
    func testWindowBurst(covered: Bool, boundary: Bool) {
        testRecovery(model: false, x: 420)
        panel.orderOut(nil)
        guard let anchor else { fail("No native ring") }
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            for step in 1...2 {
                let width: CGFloat = step == 1 ? 490 : 440
                let x = width - 110
                var notified = false
                DispatchQueue.main.sync {
                    self.host.setContentSize(CGSize(width: width + 20, height: 300))
                    self.composer.frame.size.width = width + 20
                    self.composer.subviews.first { $0 is NSTextView }!.frame.size.width = width - 45
                    anchor.frame.origin.x = x + 20
                    self.afterWindowSnapshot = {
                        self.host.setContentSize(CGSize(width: width, height: 300))
                        self.composer.frame.size.width = width
                        anchor.frame.origin.x = x
                        if covered && step == 2 {
                            let side = FixtureGap(frame: NSRect(x: x - 112, y: 12, width: 112, height: 40))
                            side.setAccessibilityElement(true)
                            side.setAccessibilityRole(.group)
                            side.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
                            self.composer.addSubview(side)
                        }
                    }
                }
                let reads = serverReads
                let result = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], trigger: "ax",
                    onShrink: { bounds in
                        if bounds.width == width {
                            require(self.serverReads == reads + 1, "Window shrink reported after the next search")
                            notified = true
                        }
                    })
                require(serverReads - reads <= 2, "Only one fresh lookup is allowed")
                if boundary { require(notified, "Late shrink did not invalidate the old panel") }
                DispatchQueue.main.sync {
                    require(self.afterWindowSnapshot == nil, "No resize during delivery")
                    if covered && step == 2 {
                        guard case .mainIndicatorUnavailable = result else { fail("Expected covered slot, got \(result)") }
                    } else {
                        let live = self.host.convertToScreen(self.composer.convert(anchor.frame, to: nil))
                        guard case .aligned(let rect) = result, abs(rect.maxX + 8 - live.minX) <= 1 else {
                            fail("Window burst step \(step) lost the fresh target: \(result)")
                        }
                    }
                }
            }
            DispatchQueue.main.async { self.sidebarCheckCompleted = true }
        }
        let deadline = uptime + 2
        while !sidebarCheckCompleted && uptime < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        require(sidebarCheckCompleted, "Window burst timed out")
        print("Window burst verified, covered=\(covered), boundary=\(boundary)")
    }

    func testContinuousResize(covered: Bool) {
        testRecovery(model: false, x: 420)
        panel.orderOut(nil)
        guard let anchor, let editor = composer.subviews.first(where: { $0 is NSTextView }) else { fail("Missing controls") }
        let gap = FixtureGap(frame: NSRect(x: 20, y: 14, width: 385, height: 36))
        gap.setAccessibilityElement(true)
        gap.setAccessibilityRole(.group)
        composer.addSubview(gap, positioned: .below, relativeTo: anchor)
        composer.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let start = uptime
            for step in 1...4 {
                let x: CGFloat = [270, 420, 385, 350][step - 1]
                DispatchQueue.main.sync { [self] in
                    gap.onHit = { [composer = self.composer] in
                        editor.frame.size.width = x + 45
                        anchor.frame.origin.x = x
                        if step == 4 && covered {
                            let side = FixtureGap(frame: NSRect(x: x - 110, y: 12, width: 110, height: 40))
                            side.setAccessibilityElement(true)
                            side.setAccessibilityRole(.group)
                            side.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
                            composer.addSubview(side)
                        }
                    }
                }
                let result = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], trigger: "ax")
                DispatchQueue.main.sync { [self] in
                    require(gap.onHit == nil, "The resize must occur during clearance")
                    if step == 4 && covered {
                        guard case .mainIndicatorUnavailable = result else { fail("Expected a fresh sidebar hit, got \(result)") }
                    } else {
                        let live = self.host.convertToScreen(self.composer.convert(anchor.frame, to: nil))
                        guard case .aligned(let rect) = result, abs(rect.maxX + 8 - live.minX) <= 1,
                              abs(rect.midY - (self.screenTop - live.midY)) <= 1 else {
                            fail("Resize step \(step) lost the moving pair: \(result)")
                        }
                    }
                }
            }
            DispatchQueue.main.async { [self] in
                print("Continuous resize: 4 steps in \(Int((uptime - start) * 1000)) ms, covered=\(covered)")
                sidebarCheckCompleted = true
            }
        }
        let deadline = uptime + 2
        while !sidebarCheckCompleted && uptime < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        require(sidebarCheckCompleted, "Continuous resize timed out")
    }

    func testPresentationPass(_ scenario: String) {
        let cold = scenario == "foreground"
        let covered = scenario.hasSuffix("-cover")
        let resizing = scenario.hasPrefix("resizing")
        let hostRace = scenario.hasPrefix("host-race")
        let gap = FixtureGap(frame: NSRect(x: 310, y: 14, width: 105, height: 36))
        gap.setAccessibilityElement(true)
        gap.setAccessibilityRole(.group)
        if cold {
            host.makeFirstResponder(nil)
            showAnchor(title: "GPT-6.1 Sol", x: 420)
        } else {
            testRecovery(model: false, x: 420)
            panel.orderOut(nil)
        }
        guard let anchor else { fail("Missing anchor") }
        composer.addSubview(gap)
        composer.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        if !cold {
            let move = { [composer] in
                if resizing {
                    let editor = composer.subviews.compactMap { $0 as? NSTextView }.first!
                    editor.frame.size.width -= 80
                }
                anchor.frame.origin.x = 270
                if covered {
                    let side = FixtureGap(frame: NSRect(x: 155, y: 13, width: 130, height: 40))
                    side.setAccessibilityElement(true)
                    side.setAccessibilityRole(.group)
                    side.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
                    composer.addSubview(side)
                }
            }
            if hostRace { onUnconfirmedWindow = move }
            else { gap.onHit = move }
        }
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let start = uptime
            let result = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], collectClearance: true)
            let trace = locator.recoveryTraceFields(startedAt: start)
            DispatchQueue.main.async { [self] in
                require(gap.onHit == nil && onUnconfirmedWindow == nil, "Expected a change during clearance: \(trace)")
                if covered {
                    guard case .mainIndicatorUnavailable = result, trace.contains("sidebar_hit=true")
                        else { fail("New obstruction must win: \(trace)") }
                } else {
                    let live = host.convertToScreen(composer.convert(anchor.frame, to: nil))
                    guard case .aligned(let rect) = result, abs(rect.maxX + 8 - live.minX) <= 1,
                          abs(rect.midY - (screenTop - live.midY)) <= 1,
                          trace.contains("fresh_anchor=true") else { fail("\(scenario): \(trace)") }
                }
                print("\(scenario) in \(Int((uptime - start) * 1000)) ms: \(trace)")
                sidebarCheckCompleted = true
            }
        }
        let deadline = uptime + 2
        while !sidebarCheckCompleted && uptime < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        require(sidebarCheckCompleted, "Presentation probe did not complete")
    }

    func testDrift(_ scenario: DriftCase) {
        let duringProbe = scenario != .blocked
        testRecovery(model: scenario == .model, x: duringProbe ? 420 : 328)
        guard let anchor, let editor = composer.subviews.first(where: { $0 is NSTextView }) else {
            fail("Missing fixture controls")
        }
        panel.orderOut(nil)
        let gap = FixtureGap(frame: NSRect(x: 310, y: 14, width: 105, height: 36))
        let blocker = NSButton(title: "Toolbar", target: nil, action: nil)
        if duringProbe {
            // Change the layout during the free-space check, after sampling the anchor.
            gap.setAccessibilityElement(true)
            gap.setAccessibilityRole(.group)
            composer.addSubview(gap)
        } else {
            // The old slot is clear but the new ring's slot is occupied.
            anchor.frame.origin.x = 420
            blocker.frame = NSRect(x: 396, y: 19, width: 20, height: 24)
            composer.addSubview(blocker)
        }
        composer.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        if duringProbe {
            gap.onHit = { [composer] in
                composer.frame = NSRect(x: 0, y: 3, width: 340, height: 150)
                editor.frame.size.width = 275
                if scenario == .editorFirst {
                    // AX reports the narrower editor before the footer follows.
                    // Keep the native ring at its original screen position.
                    anchor.frame.origin.y += 42
                } else {
                    anchor.frame.origin.x = 228
                }
            }
        }
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let start = uptime
            let location = locator.locate(pid: getpid(), sizes: [Self.overlaySize], collectClearance: true)
            let details = locator.recoveryTraceFields(startedAt: start)
            DispatchQueue.main.async { [self] in
                require(gap.onHit == nil, "The gap probe never ran: \(details)")
                let live = host.convertToScreen(composer.convert(anchor.frame, to: nil))
                let bounds = host.convertToScreen(composer.convert(composer.bounds, to: nil))
                switch location {
                case .aligned(let rect):
                    fail("Stale placement \(location) dx=\(rect.maxX + 8 - live.minX) dy=\(rect.midY - (screenTop - live.midY)) overrun=\(rect.maxX - bounds.maxX) \(details)")
                case .indicatorUnavailable where duringProbe, .obstructed where !duringProbe: break
                default: fail("Unexpected rejection \(location): \(details)")
                }
                sidebarCheckCompleted = true
            }
        }
        let deadline = uptime + 2
        while !sidebarCheckCompleted && uptime < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        require(sidebarCheckCompleted, "Timed out verifying drift rejection")
        if scenario == .editorFirst { anchor.frame.origin = NSPoint(x: 228, y: 19) }
        gap.removeFromSuperview()
        blocker.removeFromSuperview()
        // Resume through the same scheduler that handles a rejected result.
        let transition = uptime
        alignedAt = nil
        anchorVisibleAt = transition
        recovery.reset(at: transition)
        guard let attempt = recovery.next(at: transition, searching: locator.searchInProgress,
                controlsMissing: duringProbe && locator.canRetryMissingControlsSoon,
                waitForMissingAnchor: locator.canWatchMissingAnchor) else {
            fail("Rejection did not get a recovery attempt")
        }
        retry = attempt.schedule { [self] in
            retry = nil
            lookup(trigger: "recovery")
        }
        while uptime - transition < 2 && (alignedAt == nil || !panelIsOnScreen()) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        require(alignedAt != nil && panelIsOnScreen() && uptime - transition <= 2,
                "The moved control did not regain its overlay: \(lastResult)")
        requireOverlayAligned()
        print("Composer stale position rejected: scenario=\(scenario.rawValue) restore_ms=\(Int((uptime - transition) * 1000))")
    }

    func testModelRefresh(covered: Bool, missing: Bool = false) {
        testRecovery(model: true, x: 420)
        panel.orderOut(nil)
        guard let anchor else { fail("Expected a model") }
        let hit = FixtureGap(frame: anchor.frame)
        hit.setAccessibilityElement(true)
        hit.setAccessibilityRole(.group)
        let document = NSAccessibilityElement()
        document.setAccessibilityParent(content)
        document.setAccessibilityRole(.group)
        document.setAccessibilityFrame(host.convertToScreen(content.convert(content.bounds, to: nil)))
        hit.omitHit = missing
        hit.accessibilityHit = document
        composer.addSubview(hit)
        var reads = 0
        hit.onSample = { [weak hit, composer] in
            reads += 1
            guard reads == (missing ? 1 : 4) else { return }
            hit?.removeFromSuperview()
            anchor.frame.origin.x = 290
            if covered {
                let side = FixtureGap(frame: anchor.frame)
                side.setAccessibilityElement(true)
                side.setAccessibilityRole(.group)
                side.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
                composer.addSubview(side)
            }
        }
        let ms = checkPlacement(covered: covered, since: uptime)
        require(reads == (missing ? 1 : 4), "The first model check must finish before revalidation")
        if !covered { requireOverlayAligned() }
        print("Model refresh covered=\(covered) elapsed_ms=\(ms)")
    }

    func testAmbiguousModel() {
        testRecovery(model: true, x: 420)
        guard let anchor else { fail("Expected the main model") }
        panel.orderOut(nil)
        let hit = FixtureGap(frame: anchor.frame)
        hit.setAccessibilityElement(true)
        hit.setAccessibilityRole(.group)
        composer.addSubview(hit)
        let group = NSAccessibilityElement()
        group.setAccessibilityParent(content)
        group.setAccessibilityRole(.group)
        group.setAccessibilityFrame(host.convertToScreen(content.convert(content.bounds, to: nil)))
        var probes = 0
        // While the footer is rebuilding, all three application hits resolve
        // to the document. Only a fresh, positive hit can confirm the model.
        hit.accessibilityHit = group
        hit.onSample = { probes += 1 }
        _ = checkPlacement(covered: true, since: uptime, unconfirmed: true, singlePass: true)
        require(probes == 4, "A document-only hit needs one bounded system check")
        probes = 0
        _ = checkPlacement(covered: true, since: uptime, unconfirmed: true)
        require(probes == 8, "A persistent document must remain hidden after one fresh lookup")
        probes = 0
        _ = checkPlacement(covered: true, since: uptime, unconfirmed: true)
        require(probes == 4, "Repeated ambiguous hits must respect the cooldown")
        probes = 0
        hit.onSample = { [weak hit] in
            probes += 1
            if probes == 3 { hit?.removeFromSuperview() }
        }
        _ = checkPlacement(covered: false, since: uptime)
        require(probes == 3, "Expected three ambiguous application hits, got \(probes)")
        requireOverlayAligned()
        // A covering sidebar underneath the transient document cannot pass
        // the same confirmation, even though AX still lists the model.
        let sidebar = FixtureGap(frame: anchor.frame)
        sidebar.setAccessibilityElement(true)
        sidebar.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
        sidebar.setAccessibilityRole(.group)
        composer.addSubview(sidebar)
        probes = 0
        composer.addSubview(hit)
        _ = checkPlacement(covered: true, since: uptime)
        require(probes == 3, "The sidebar must be detected on the system check")
        sidebar.removeFromSuperview()
        _ = checkPlacement(covered: false, since: uptime)
        requireOverlayAligned()
        print("Composer model: checked the live button and sidebar after ambiguous document hits")
    }

    func testRingReturn() {
        testRecovery(model: true, x: 420)
        guard let model = anchor else { fail("Expected fallback model") }
        // Native ring appears underneath the panel, without an AX notification.
        // The model origin does not move, so watching its position alone misses it.
        let button = NSButton(title: "Context usage: 37%", target: nil, action: nil)
        button.frame = NSRect(x: 334, y: 19, width: 34, height: 24)
        composer.addSubview(button)
        composer.displayIfNeeded()
        let live = host.convertToScreen(composer.convert(button.frame, to: nil))
        require(live.intersects(panel.frame), "The native ring should have reappeared beneath the model fallback")
        anchor = button
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let state = locator.probeRing(pid: getpid()).state
            DispatchQueue.main.async { [self] in
                require(state == .revalidate, "First model probe missed the restored ring: \(state)")
                sidebarCheckCompleted = true
            }
        }
        let deadline = uptime + 2
        while uptime < deadline && !sidebarCheckCompleted {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        require(sidebarCheckCompleted, "Model probe did not finish")
        panel.orderOut(nil)
        _ = checkPlacement(covered: false, since: uptime)
        requireOverlayAligned()
        model.removeFromSuperview()
        print("Composer model: first existing position watch reclaimed the native ring")
    }

    func testSidebarCoverage() {
        require(panelIsOnScreen(), "Start with an overlay on the main model button")
        // AppKit leaves blank space without an AX hit by default. Give the
        // exposed footer an accessible group for positive ownership checks.
        let gap = FixtureGap(frame: NSRect(x: 220, y: 14, width: 104, height: 40))
        gap.setAccessibilityElement(true)
        gap.setAccessibilityRole(.group)
        composer.addSubview(gap)
        defer { gap.removeFromSuperview() }
        let sideChat = FixtureGap(frame: NSRect(x: 205, y: 14, width: 225, height: 40))
        sideChat.setAccessibilityElement(true)
        sideChat.setAccessibilityRole(.group)
        sideChat.setAccessibilityLabel("Side conversation")
        sideChat.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
        guard let anchor else { fail("The main model button is missing") }
        let originalX = anchor.frame.minX
        var hideTimes = [Int]()
        var restoreTimes = [Int]()
        for iteration in 0..<10 {
            composer.addSubview(sideChat)
            hideTimes.append(checkPlacement(covered: true, since: uptime))
            anchor.frame.origin.x = originalX + (iteration.isMultiple(of: 2) ? -12 : 12)
            sideChat.removeFromSuperview()
            restoreTimes.append(checkPlacement(covered: false, since: uptime))
            requireOverlayAligned()
        }
        print("Composer sidebar: 10 cover and restore cycles, hide_ms=\(hideTimes) restore_ms=\(restoreTimes)")
    }

    func testMenuCoverage() {
        require(panelIsOnScreen(), "Start with an overlay beside the native context ring")
        let footprint = composer.convert(host.convertFromScreen(panel.frame), from: nil)
        let cases: [(role: NSAccessibility.Role, wrappers: Int, leaf: NSAccessibility.Role?)] = [
            (.menu, 0, nil), (.menuItem, 0, nil), (.menu, 0, .button), (.menu, 5, .staticText),
        ]
        for (role, wrappers, leaf) in cases {
            let menu = FixtureGap(frame: footprint.insetBy(dx: -3, dy: -3))
            menu.setAccessibilityElement(true)
            menu.setAccessibilityRole(role)
            menu.setAccessibilityLabel("Help fixture")
            composer.addSubview(menu)
            if let leaf {
                let frame = host.convertToScreen(composer.convert(menu.frame, to: nil))
                var parent: any NSAccessibilityProtocol = menu
                for _ in 0..<wrappers {
                    let group = NSAccessibilityElement()
                    group.setAccessibilityRole(.group)
                    group.setAccessibilityFrame(frame)
                    group.setAccessibilityParent(parent)
                    parent.setAccessibilityChildren([group])
                    parent = group
                }
                let child = NSAccessibilityElement()
                child.setAccessibilityRole(leaf)
                child.setAccessibilityFrame(frame)
                child.setAccessibilityLabel("Help item")
                child.setAccessibilityParent(parent)
                parent.setAccessibilityChildren([child])
                menu.accessibilityHit = child
            }
            // The real overlay belongs to a different process, so Codex's
            // AX hit test can see its own menu beneath the overlay window.
            panel.order(.below, relativeTo: host.windowNumber)
            let hidden = checkPlacement(covered: true, since: uptime, menuProbe: "toolbar")
            menu.removeFromSuperview()
            let restored = checkPlacement(covered: false, since: uptime)
            requireOverlayAligned()
            print("Composer menu: \(role.rawValue) wrappers=\(wrappers) leaf=\(leaf?.rawValue ?? "none") hide_ms=\(hidden) restore_ms=\(restored)")
        }
    }

    func testMenuCoversRetainedPosition() {
        guard let anchor else { fail("A retained position needs an initial native ring") }
        require(panelIsOnScreen(), "Start with a visible native-ring overlay")
        let footprint = composer.convert(host.convertFromScreen(panel.frame), from: nil)
        let menu = FixtureGap(frame: CGRect(x: footprint.minX - 4, y: footprint.minY - 3,
                                             width: 28, height: footprint.height + 6))
        menu.setAccessibilityElement(true)
        menu.setAccessibilityRole(.menu)
        menu.setAccessibilityLabel("Help fixture")
        let shift: CGFloat = 48
        let control = NSButton(title: "Toolbar control", target: nil, action: nil)
        control.frame = CGRect(x: footprint.maxX + shift - 16, y: footprint.minY,
                               width: 22, height: footprint.height)
        anchor.frame.origin.x += shift
        composer.addSubview(control)
        composer.addSubview(menu)
        panel.order(.below, relativeTo: host.windowNumber)
        let hidden = checkPlacement(covered: true, since: uptime, menuProbe: "retained")
        menu.removeFromSuperview()
        control.removeFromSuperview()
        let restored = checkPlacement(covered: false, since: uptime)
        requireOverlayAligned()
        print("Composer menu over retained position: hide_ms=\(hidden) restore_ms=\(restored)")
    }

    func testMenuEventCoverage() {
        require(panelIsOnScreen(), "Start beside the current native ring")
        let footprint = composer.convert(host.convertFromScreen(panel.frame), from: nil)
        let menu = FixtureGap(frame: footprint.insetBy(dx: -3, dy: -3))
        menu.setAccessibilityElement(true)
        menu.setAccessibilityRole(.menu)
        composer.addSubview(menu)
        openMenus.reset()
        events.observe(pid: getpid(), elements: [])
        // Simulate a point lookup resolving to a separate group beneath an
        // announced menu, even though the two occupy the same coordinates.
        let hit = FixtureGap(frame: menu.frame)
        hit.setAccessibilityElement(true)
        hit.setAccessibilityRole(.group)
        composer.addSubview(hit)
        func waitForMenuNotification(_ name: String, open: Bool) {
            let deadline = uptime + 1
            // Observer registration is asynchronous. Duplicate opens must
            // resolve to the same element without growing the active list.
            repeat {
                NSAccessibility.post(element: menu, notification: NSAccessibility.Notification(rawValue: name))
                RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            } while openMenus.elements.isEmpty == open && uptime < deadline
            require(openMenus.elements.count == (open ? 1 : 0), "Did not receive a usable \(name) notification")
        }
        waitForMenuNotification(kAXMenuOpenedNotification, open: true)
        // A distant menu must not cause a main-composer flicker.
        menu.frame.origin.y += 62
        _ = checkPlacement(covered: false, since: uptime, openMenus: openMenus.elements)
        menu.frame.origin.y -= 62
        panel.order(.below, relativeTo: host.windowNumber)
        let hidden = checkPlacement(covered: true, since: uptime, menuProbe: "event", openMenus: openMenus.elements)
        // Close removes the record even when AppKit can still resolve the old geometry.
        waitForMenuNotification(kAXMenuClosedNotification, open: false)
        let restored = checkPlacement(covered: false, since: uptime, openMenus: openMenus.elements)
        hit.removeFromSuperview()
        menu.removeFromSuperview()
        print("Composer announced menu: hide_ms=\(hidden) restore_ms=\(restored)")
    }

    enum CardLayout { case narrow, rebuilt, crowded, secondary, series, clearance, retries, eventRetries, native }

    func testQuestionWithoutFooter(transientHit: Bool = false, drag: Bool = false, slow: Bool = false,
                                   blocked: Bool = false, high: Bool = false, next: Bool = false,
                                   deep: Bool = false, extraHit: Bool = false, split: Bool = false,
                                   race: String? = nil, exhausted: Bool = false, layout: CardLayout? = nil) {
        let editor = composer.subviews.compactMap { $0 as? NSTextView }.first!
        host.makeFirstResponder(editor)
        let prompt = NSTextField(labelWithString: "Choose a fixture response")
        prompt.frame = CGRect(x: 22, y: 125, width: 210, height: 20)
        composer.addSubview(prompt)
        let skip = NSButton(title: "Skip", target: nil, action: nil)
        skip.frame = CGRect(x: 365, y: 15, width: 68, height: 28)
        let send = NSButton(title: next ? "Next" : "Send", target: nil, action: nil)
        send.frame = CGRect(x: 443, y: 15, width: 70, height: 28)
        composer.addSubview(send)
        let sideChat = FixtureGap(frame: content.bounds)
        sideChat.setAccessibilityElement(true)
        sideChat.setAccessibilityRole(.group)
        sideChat.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
        let toScreen = { (view: NSView) in
            self.host.convertToScreen(view.convert(view.bounds, to: nil))
        }
        func check(show: Bool, trigger: String = "request", native: Bool = false, message: String) {
            content.displayIfNeeded()
            let settle = (layout == .retries || layout == .eventRetries) && trigger != "request" ? 0.002 : 0.05
            RunLoop.main.run(until: Date().addingTimeInterval(settle))
            sidebarCheckCompleted = false
            lookupQueue.async { [self] in
                let location = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], trigger: trigger)
                let trace = locator.recoveryTraceFields(startedAt: uptime)
                DispatchQueue.main.async { [self] in
                    switch location {
                    case .aligned(let bounds):
                        require(show, "\(message): \(trace)")
                        let screen = CGRect(x: bounds.minX, y: screenTop - bounds.maxY,
                                            width: bounds.width, height: bounds.height)
                        if native {
                            require(trace.contains("anchor=native-ring") && !trace.contains("question="), trace)
                        } else {
                            require([editor, prompt, skip, send].filter { $0.window === host }.allSatisfy { !screen.intersects(toScreen($0)) },
                                    "The question overlay covers card content")
                        }
                        if trigger == "periodic" {
                            require(trace.contains("question=confirmed-live") || (transientHit && trace.contains("question=confirmed-system")), "Periodic lookup must confirm the current card: \(trace)")
                        }
                        panel.setFrame(screen, display: true)
                        panel.orderFrontRegardless()
                    default:
                        require(!show, "\(message): \(trace)")
                        panel.orderOut(nil)
                    }
                    sidebarCheckCompleted = true
                }
            }
            let deadline = uptime + 2
            while uptime < deadline {
                if sidebarCheckCompleted && (show ? panelIsOnScreen() : !panel.isVisible) { return }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            fail("The WindowServer did not confirm the expected visibility: \(message)")
        }
        check(show: false, message: "A regular editor and Send button are not a question")
        composer.addSubview(skip)
        if split {
            // The chat editor can remain focused below a separate answer row.
            editor.frame = NSRect(x: 40, y: 4, width: 405, height: 36)
            let answers = NSView(frame: NSRect(x: 0, y: 52, width: 550, height: 98))
            answers.setAccessibilityElement(true)
            answers.setAccessibilityRole(.group)
            composer.addSubview(answers)
            for action in [skip, send] {
                action.removeFromSuperview()
                answers.addSubview(action)
            }
            check(show: false, message: "Do not combine a chat editor with unrelated actions above it")
            let field = NSTextView(frame: NSRect(x: 45, y: 18, width: 310, height: 21))
            answers.addSubview(field)
            check(show: true, message: "Find the paired answer row above the focused main editor")
            content.addSubview(sideChat)
            check(show: false, message: "Covered answer row must hide")
            sideChat.removeFromSuperview()
            check(show: true, trigger: "recovery", message: "Exposed answer row should recover")
            field.removeFromSuperview()
            check(show: false, message: "Do not retain a retired answer row")
            return
        }
        if deep {
            let box = editor.frame
            var parent = composer
            for index in 0..<7 {
                let wrapper = NSView(frame: index == 0 ? box : parent.bounds)
                wrapper.setAccessibilityElement(true)
                wrapper.setAccessibilityRole(.group)
                parent.addSubview(wrapper)
                parent = wrapper
            }
            editor.removeFromSuperview()
            editor.frame = parent.bounds
            parent.addSubview(editor)
            host.makeFirstResponder(editor)
        }
        if high {
            skip.frame.origin.y = 112
            send.frame.origin.y = 112
            check(show: false, message: "Cannot rely on unverified actions")
            let trace = locator.recoveryTraceFields(startedAt: uptime)
            require(trace.contains("question=footer-empty"), "Missing bounded footer diagnosis: \(trace)")
            print(trace)
            return
        }
        check(show: true, message: "A main question card without either footer anchor must remain visible")
        if drag {
            let before = panel.frame
            let reads = serverReads
            require(locator.hasVisibleTrackingAnchor && locator.probeRing(pid: getpid()).state == .stationary,
                    "A question without a footer has no position watch")
            require(serverReads == reads && locator.backgroundSnapshot == nil, "Stationary card must not query windows or create a lease")
            composer.frame.size.width -= 80
            editor.frame.size.width -= 80
            skip.frame.origin.x -= 80
            send.frame.origin.x -= 80
            composer.displayIfNeeded()
            let start = uptime
            require(locator.probeRing(pid: getpid()).state == .moved, "Card resize did not invalidate its position")
            check(show: true, trigger: "position-watch", message: "Question must follow the right edge")
            require(abs(before.maxX - panel.frame.maxX - 80) <= 1, "Card kept the old overlay position")
            require(locator.anchorSampledAt.map { $0 >= start } == true, "Missing fresh timestamp after card movement")
            print("Question drag: fresh overlay in \(Int((uptime - start) * 1000)) ms after probe")
            composer.frame.size.width += 80
            editor.frame.size.width += 80
            skip.frame.origin.x += 80
            send.frame.origin.x += 80
            content.addSubview(sideChat)
            require(locator.probeRing(pid: getpid()).state == .moved, "Card expansion was missed")
            check(show: false, trigger: "position-watch", message: "A sidebar over the new target must win")
            sideChat.removeFromSuperview()
            let exposed = uptime
            check(show: true, trigger: "recovery", message: "Card must recover after a covered drag")
            require(uptime - exposed < 2, "Exposed question missed the two second deadline")
            print("Card exposed after drag, visible_ms=\(Int((uptime - exposed) * 1000))")
        }
        if layout == .native {
            // The native controls can return a frame before the old actions retire.
            showAnchor(title: "Context usage: 32%", x: 270)
            check(show: true, trigger: "ax", native: true, message: "A live ring must outrank a still attached card")
            requireOverlayAligned()
            print("Native ring took over while the former question actions were still attached")
            return
        }
        if layout == .narrow || layout == .rebuilt || layout == .crowded || layout == .secondary {
            let before = panel.frame
            // Simulate a narrow layout replacing the text area without focus.
            // The unrelated document exceeds a single global AX search slice.
            let transcript = NSView(frame: NSRect(x: 0, y: 0, width: 450, height: 40))
            transcript.setAccessibilityElement(true)
            transcript.setAccessibilityRole(.group)
            for _ in 0..<160 {
                let row = NSTextField(labelWithString: "History")
                row.frame = NSRect(x: 5, y: 2, width: 90, height: 18)
                transcript.addSubview(row)
            }
            content.addSubview(transcript)
            host.makeFirstResponder(nil)
            editor.removeFromSuperview()
            host.setContentSize(NSSize(width: 470, height: content.frame.height))
            composer.frame.size.width -= 80
            skip.frame.origin.x -= 80
            send.frame.origin.x -= 80
            let replacement = NSTextView(frame: NSRect(x: 30, y: 55, width: 385, height: 70))
            replacement.setAccessibilityLabel("Work with Codex")
            if layout == .rebuilt {
                let rebuilt = NSView(frame: composer.frame)
                rebuilt.setAccessibilityElement(true)
                rebuilt.setAccessibilityRole(.group)
                content.replaceSubview(composer, with: rebuilt)
                for view in [skip, send, prompt, replacement] as [NSView] {
                    view.removeFromSuperview()
                    rebuilt.addSubview(view)
                }
            } else if layout == .crowded {
                // A long list of choices may exceed the local card scan, but
                // the replaced input still occupies the same hierarchy slot.
                composer.addSubview(replacement, positioned: .below, relativeTo: prompt)
                for _ in 0..<60 {
                    let label = NSTextField(labelWithString: "Choice")
                    label.frame = NSRect(x: 22, y: 125, width: 88, height: 20)
                    composer.addSubview(label)
                }
            } else { composer.addSubview(replacement) }
            host.makeFirstResponder(nil)
            if layout == .secondary {
                composer.setAccessibilityIdentifier("app-shell-tab-panel-fixture")
                check(show: false, trigger: "position-watch", message: "A matching child path in the sidebar must be rejected")
                composer.setAccessibilityIdentifier("main-question")
            }
            if blocked { content.addSubview(sideChat) }
            check(show: !blocked, trigger: "position-watch", message: "Find the new question editor within one search slice")
            if layout != .secondary {
                require(locator.recoveryTraceFields(startedAt: uptime).contains("card_editor_found=true"),
                        "The narrow editor was not rebound through the local card")
            }
            if blocked {
                sideChat.removeFromSuperview()
                check(show: true, trigger: "recovery", message: "Recover the narrow question when exposed")
            }
            require(abs(before.maxX - panel.frame.maxX - 80) <= 1 && !panel.frame.intersects(toScreen(replacement)),
                    "The narrow card must use fresh geometry and avoid the new editor")
            replacement.removeFromSuperview()
            check(show: false, trigger: "position-watch", message: "The buttons alone cannot substitute for a missing editor")
            print("Replaced narrow question editor: blocked=\(blocked), recovered and then retired")
            return
        }
        if layout == .retries || layout == .eventRetries {
            let event = layout == .eventRetries
            let before = panel.frame
            composer.frame.size.width -= 68
            editor.frame.size.width -= 68
            skip.frame.origin.x -= 68
            send.frame.origin.x -= 68
            let hit = FixtureGap(frame: content.convert(send.bounds, from: send))
            hit.setAccessibilityElement(true)
            hit.setAccessibilityRole(.group)
            content.addSubview(hit)
            let start = uptime
            recovery.reset(at: event ? start : start - 3)
            // A layout event can trigger a lookup directly, with no position probe.
            let moving = !event && locator.probeRing(pid: getpid()).state == .moved
            require(event || moving, "Did not detect the card movement")
            var delays = [Int]()
            for attempt in 0..<8 {
                let reason = attempt == 0 ? (event ? "ax" : "probe32") : "recovery"
                check(show: false, trigger: reason, message: "An obstruction cannot be treated as a visible card")
                let inconclusive = locator.questionHitUnconfirmed
                require(inconclusive && !locator.trackingQuestion, "Expected missing live hit without adopting the old position")
                recovery.beginAfterLoss(at: uptime, reason: reason, questionProbe: !event && attempt == 0,
                                        movingQuestion: locator.questionMotionDetected || (moving && attempt == 0))
                guard let retry = recovery.next(at: uptime, searching: locator.searchInProgress,
                                                controlsMissing: locator.canRetryMissingControlsSoon,
                                                questionHitUnconfirmed: inconclusive) else { fail("Card retry was dropped") }
                if attempt == 0 {
                    require(locator.recoveryTraceFields(startedAt: start).contains("card_motion=true"), "Missing motion marker")
                    require(retry.delay == 0.016, "A changed card missed its fast wait after \(reason): \(retry.delay)")
                }
                delays.append(Int((retry.delay * 1000).rounded()))
                var fired = false
                let task = retry.schedule { fired = true }
                while !fired && uptime - start < 2 {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.002))
                }
                task.cancel()
                require(fired, "Missing one-shot card retry")
            }
            hit.removeFromSuperview()
            check(show: true, trigger: "recovery", message: "The first live hit must restore the card")
            require(abs(panel.frame.maxX - before.maxX + 68) <= 1 && uptime - start < 2 && !locator.questionHitUnconfirmed,
                    "The eighth retry must use the new frame within two seconds")
            print("Eight question retries, waits_ms=\(delays) visible_ms=\(Int((uptime - start) * 1000))")
            return
        }
        if layout == .clearance {
            // The submit hit succeeds. Force another move during clearance.
            let before = panel.frame
            panel.orderOut(nil)
            let gap = FixtureGap(frame: content.convert(host.convertFromScreen(before), from: nil))
            gap.setAccessibilityElement(true)
            gap.setAccessibilityRole(.group)
            gap.onHit = { [weak gap, composer] in
                gap?.removeFromSuperview()
                Thread.sleep(forTimeInterval: 0.034)
                composer.frame.size.width -= 75
                editor.frame.size.width -= 75
                skip.frame.origin.x -= 75
                send.frame.origin.x -= 75
                if blocked { self.content.addSubview(sideChat) }
            }
            content.addSubview(gap)
            check(show: !blocked, trigger: "reflow-watch", message: "Card moved during clearance")
            require(gap.onHit == nil, "Did not exercise the clearance race")
            if blocked {
                sideChat.removeFromSuperview()
                check(show: true, trigger: "recovery", message: "Uncovered clearance race did not recover")
            }
            require(abs(panel.frame.maxX - before.maxX + 75) <= 1, "Stale frame after clearance")
            print("Card rechecked after movement during clearance, covered=\(blocked)")
            return
        }
        if layout == .series {
            let start = uptime
            for (i, step) in [CGFloat(-44), -36, 16, 26, -14, 52].enumerated() {
                let before = panel.frame
                let hit = FixtureGap(frame: content.convert(send.bounds, from: send))
                hit.setAccessibilityElement(true)
                hit.setAccessibilityRole(.group)
                var hits = 0
                let covered = blocked && i == 5
                hit.onSample = { [weak hit, composer] in
                    hits += 1
                    guard hits == 2 else { return }
                    hit?.removeFromSuperview()
                    composer.frame.size.width += step
                    editor.frame.size.width += step
                    skip.frame.origin.x += step
                    send.frame.origin.x += step
                    if covered { self.content.addSubview(sideChat) }
                }
                content.addSubview(hit)
                let trigger = ["position-watch", "probe32", "reflow-watch"][i % 3]
                check(show: !covered, trigger: trigger, message: "Card movement \(i) was lost during a continuous drag")
                require(hits == 2, "Each movement must happen during the second hit")
                if covered {
                    let trace = locator.recoveryTraceFields(startedAt: start)
                    require(trace.contains("sidebar_hit=true"), "Coverage on rebind was not identified: \(trace)")
                    sideChat.removeFromSuperview()
                    let exposed = uptime
                    check(show: true, trigger: "recovery", message: "Uncovered moving card did not recover")
                    require(uptime - exposed < 2)
                    print("Card drag exposed_ms=\(Int((uptime - exposed) * 1000))")
                }
                require(abs(panel.frame.maxX - before.maxX - step) <= 1, "The moving card used an obsolete frame")
            }
            print("Continuous question drag: six live rebinds, covered=\(blocked), elapsed_ms=\(Int((uptime - start) * 1000))")
        } else if let race {
            // During hit verification the live card moves a second time.
            // No intervening AX notification or scheduled recovery is allowed.
            let before = panel.frame
            let hit = FixtureGap(frame: content.convert(send.bounds, from: send))
            hit.setAccessibilityElement(true)
            hit.setAccessibilityRole(.group)
            hit.omitHit = race == "missing"
            var hits = 0
            hit.onSample = { [weak hit, composer] in
                hits += 1
                if slow && hits == 1 { Thread.sleep(forTimeInterval: 0.034) }
                guard hits == 2 else { return }
                hit?.removeFromSuperview()
                composer.frame.size.width -= 80
                editor.frame.size.width -= 80
                skip.frame.origin.x -= 80
                send.frame.origin.x -= 80
                if blocked { self.content.addSubview(sideChat) }
            }
            content.addSubview(hit)
            check(show: !blocked, trigger: "position-watch", message: "Rebind a moving card before publishing a miss")
            require(hits == 2, "Both probes must see the obsolete target")
            if blocked { sideChat.removeFromSuperview() }
            else {
                require(abs(before.maxX - panel.frame.maxX - 80) <= 1, "Wrong frame after mid-hit resize")
                require(locator.composerResizedHorizontally, "Freshly rebound card must continue tracking")
            }
            // Restore the original footer width before testing native takeover.
            composer.frame.size.width += 80
            editor.frame.size.width += 80
            skip.frame.origin.x += 80
            send.frame.origin.x += 80
        }
        if transientHit {
            let hit = FixtureGap(frame: content.convert(send.bounds, from: send))
            hit.setAccessibilityElement(true)
            hit.setAccessibilityRole(.group)
            hit.accessibilityHit = host
            var hits = 0
            hit.onSample = { [weak hit] in
                hits += 1
                if slow && hits == 1 { Thread.sleep(forTimeInterval: 0.034) }
                if hits == (exhausted ? 7 : extraHit ? 5 : 4) {
                    hit?.removeFromSuperview()
                    if blocked { self.content.addSubview(sideChat) }
                }
            }
            content.addSubview(hit)
            check(show: !blocked, trigger: "periodic", message: "A transient ancestor hit must be checked again before hiding")
            if blocked { sideChat.removeFromSuperview() }
            require(hits == (exhausted ? 7 : extraHit ? 5 : 4), "Expected application and system hits on the window ancestor, got \(hits)")
        }
        for _ in 0..<5 {
            check(show: true, trigger: "periodic", message: "A confirmed question card must remain visible across periodic checks")
        }
        content.addSubview(sideChat)
        check(show: false, message: "A sidebar covering the entire question card must hide the overlay")
        sideChat.removeFromSuperview()
        check(show: true, message: "An exposed main question card must recover")
        skip.removeFromSuperview()
        check(show: false, message: "A retired question card cannot retain its previous position")
        prompt.removeFromSuperview()
        send.removeFromSuperview()
        showAnchor(title: "Context usage: 32%", x: 420)
        check(show: true, native: true, message: "The native ring must take over when the question ends")
        requireOverlayAligned()
        print("Question card placement: verified missing anchor, periodic checks, non-overlap, sidebar coverage and native recovery")
    }

    func testWindowResize() {
        guard let anchor else { fail("The control to follow during window resize is missing") }
        let originalSize = host.contentRect(forFrameRect: host.frame).size
        let trailing = composer.frame.width - anchor.frame.maxX
        let gap = FixtureGap(frame: NSRect(x: 0, y: 14, width: 0, height: 40))
        gap.setAccessibilityElement(true)
        gap.setAccessibilityRole(.group)
        composer.addSubview(gap, positioned: .below, relativeTo: anchor)
        defer { gap.removeFromSuperview() }
        var times = [Int]()
        var overlaps = 0
        for delta: CGFloat in [60, -40, 80, 0] {
            let width = originalSize.width + delta
            let transition = uptime
            host.setContentSize(CGSize(width: width, height: originalSize.height))
            composer.frame.size.width = width
            anchor.frame.origin.x = width - trailing - anchor.frame.width
            gap.frame.origin.x = anchor.frame.minX - Self.overlaySize.width - 12
            gap.frame.size.width = Self.overlaySize.width + 12
            require(abs(host.contentRect(forFrameRect: host.frame).width - width) <= 1,
                    "WindowServer must accept the fixture width")
            composer.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let frame = host.convertToScreen(composer.convert(anchor.frame, to: nil))
            let hit = NSWindow.windowNumber(at: NSPoint(x: frame.midX, y: frame.midY), belowWindowWithWindowNumber: 0)
            if hit == panel.windowNumber { overlaps += 1 }
            else { require(hit == host.windowNumber, "The resized fixture must be on screen") }
            // During a narrow resize the old panel can cover the new anchor's
            // coordinates. Use the normal hide and retry path before judging it.
            alignedAt = nil
            anchorVisibleAt = transition
            recovery.reset(at: transition)
            lookup(trigger: "resize")
            while uptime < transition + 2 && (alignedAt == nil || !panelIsOnScreen()) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            require(alignedAt != nil && panelIsOnScreen() && uptime - transition <= 2,
                    "The resized input never regained its visible overlay: \(lastResult)")
            requireOverlayAligned()
            times.append(Int((uptime - transition) * 1000))
        }
        require(overlaps > 0, "The resize fixture must exercise the old panel covering the moving anchor")
        print("Composer resize: four window widths, old_overlay_overlaps=\(overlaps) attached_ms=\(times)")
    }

    private func checkPlacement(covered: Bool, since transition: TimeInterval, menuProbe: String? = nil,
                                openMenus: [AXUIElement] = [], unconfirmed: Bool = false, singlePass: Bool = false) -> Int {
        // In the covering case leave the original anchor in the AX tree.
        // The locator has to reject it based on the controls now on top.
        // Finish AppKit's layout commit before reading our own process's AX tree.
        composer.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let start = uptime
            let location = singlePass
                ? locator.locate(pid: getpid(), sizes: [Self.overlaySize], openMenus: openMenus)
                : locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], openMenus: openMenus,
                                                 collectClearance: menuProbe != nil)
            let details = locator.recoveryTraceFields(startedAt: start)
            let waitingAllowed = locator.canWatchMissingAnchor
            DispatchQueue.main.async { [self] in
                if covered {
                    if unconfirmed {
                        guard case .modelVisibilityUnconfirmed = location, details.contains("reason=model-hit-unconfirmed") else {
                            fail("A document hit cannot establish model visibility: \(location), \(details)")
                        }
                    } else if let menuProbe {
                        guard case .obstructed = location, details.contains("reason=menu-covered"),
                              details.contains("menu_probe=\(menuProbe)"), details.contains("gap_hits=") else {
                            fail("A menu over the native ring's quota bar must hide it without retaining the old position: \(location), \(details)")
                        }
                        if menuProbe == "event" {
                            require(details.contains("menu_candidates=1 menu_bounds=1"), details)
                        }
                    } else if case .mainIndicatorUnavailable = location {
                        require(details.contains("reason=sidebar-covered") && !waitingAllowed)
                    } else {
                        fail("A covered model button must hide the overlay: \(details)")
                    }
                    panel.orderOut(nil)
                } else if case .aligned(let frame) = location {
                    panel.setFrame(NSRect(x: frame.minX, y: screenTop - frame.maxY, width: frame.width, height: frame.height), display: true)
                    panel.orderFrontRegardless()
                } else {
                    fail("The main overlay failed to align to the uncovered model button: \(details)")
                }
                sidebarCheckCompleted = true
            }
        }
        let deadline = transition + 2
        while uptime < deadline {
            if sidebarCheckCompleted && (covered ? !panel.isVisible : panelIsOnScreen()) { return Int((uptime - transition) * 1000) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        fail("The layout change did not reach the expected overlay visibility in 2 seconds")
    }

    private func lookup(trigger: String, followUpAt: TimeInterval? = nil, watchLayout: Bool = false) {
        require(!reading)
        reading = true
        let events = watchLayout ? events : nil
        lookupQueue.async { [self] in
            let start = uptime
            let location = locator.locateForPresentation(pid: getpid(), sizes: [Self.overlaySize], trigger: trigger)
            let details = locator.recoveryTraceFields(startedAt: start)
            let searching = locator.searchInProgress
            let needsRecovery = locator.needsRecovery
            let waitForMissingAnchor = locator.canWatchMissingAnchor
            let waitForMissingEditor = locator.canWatchMissingEditor
            let controlsMissing: Bool
            if case .indicatorUnavailable = location { controlsMissing = locator.canRetryMissingControlsSoon }
            else { controlsMissing = false }
            DispatchQueue.main.async { [self] in
                reading = false
                rounds += 1
                lastResult = details
                if case .aligned(let frame) = location, anchorVisibleAt != nil, !needsRecovery {
                    recovery.stopAnchorWatch()
                    alignedAt = uptime
                    let target = NSRect(x: frame.minX, y: screenTop - frame.maxY,
                                        width: frame.width, height: frame.height)
                    panel.setFrame(target, display: true)
                    if presentsOverlay { panel.orderFrontRegardless() }
                    return
                }
                if case .aligned = location {
                    require(anchorVisibleAt != nil, "A removed control must not reappear at stale coordinates")
                } else if anchorVisibleAt == nil { missingPasses += 1 }
                switch location {
                case .obstructed, .modelVisibilityUnconfirmed, .mainIndicatorUnavailable:
                    panel.orderOut(nil)
                default: break
                }
                let modelUnconfirmed: Bool
                if case .modelVisibilityUnconfirmed = location { modelUnconfirmed = true }
                else { modelUnconfirmed = false }
                let attempt = recovery.next(at: uptime, searching: searching, controlsMissing: controlsMissing,
                                            modelHitUnconfirmed: modelUnconfirmed, modelFollowUpAt: followUpAt,
                                            waitForMissingAnchor: waitForMissingAnchor, waitForMissingEditor: waitForMissingEditor)
                if let attempt {
                    retry = attempt.schedule { [self] in
                        retry = nil
                        let trigger = attempt.anchorWatch ? "anchor-watch" : "recovery"
                        if waitingForLayout && attempt.anchorWatch {
                            waitingForLayout = false
                            lateWake = trigger
                        }
                        lookup(trigger: trigger, followUpAt: attempt.modelRetry?.followUpAt, watchLayout: watchLayout)
                    }
                }
                if let deferred = lateAnchor, attempt?.anchorWatch != false {
                    lateAnchor = nil
                    reveal = PrecisePlacementTimer(after: deferred.delay) { [self] in
                        showAnchor(title: deferred.title, x: deferred.x)
                        waitingForLayout = true
                        if watchLayout { NSAccessibility.post(element: composer, notification: .layoutChanged) }
                    }
                }
            }
            events?.observe(pid: getpid(), elements: locator.observationElements)
        }
    }
}

@main
struct ComposerWindowRecoveryTests {
    static func main() {
        guard AXIsProcessTrusted() else {
            fputs("Composer window recovery not run: the fixture has no Accessibility access.\n", stderr)
            exit(77)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        guard let screen = NSScreen.screens.first else { fail("A fixture display is required") }
        let verifyVisibilityDeadline = CommandLine.arguments.contains("--verify-hidden-deadline")
        let fixture = ComposerWindowFixture(screen: screen, presentsOverlay: !verifyVisibilityDeadline)
        defer { fixture.close() }
        if let option = CommandLine.arguments.dropFirst().first, option.hasPrefix("--check-") {
            RunLoop.main.run(until: Date().addingTimeInterval(0.20))
            if option == "--check-silent-editor" { fixture.testSilentEditorReturn() }
            else if option.hasPrefix("--check-window-burst") {
                fixture.testWindowBurst(covered: option.hasSuffix("-cover"), boundary: option.hasSuffix("-boundary"))
            }
            else if option.hasPrefix("--check-slow-card") {
                fixture.testQuestionWithoutFooter(transientHit: true, slow: true, blocked: option.hasSuffix("-cover"))
            }
            else if option == "--check-cross-display" { fixture.testCrossDisplay() }
            else if option == "--check-split-card" { fixture.testQuestionWithoutFooter(next: true, split: true) }
            else if option == "--check-next-card" { fixture.testQuestionWithoutFooter(drag: true, next: true) }
            else if option == "--check-deep-card" { fixture.testQuestionWithoutFooter(deep: true) }
            else if option == "--check-narrow-card-sidebar" { fixture.testQuestionWithoutFooter(layout: .secondary) }
            else if option == "--check-card-native" { fixture.testQuestionWithoutFooter(layout: .native) }
            else if option.hasPrefix("--check-narrow-card") {
                let layout: ComposerWindowFixture.CardLayout = option.contains("rebuilt") ? .rebuilt :
                    (option.contains("crowded") ? .crowded : .narrow)
                fixture.testQuestionWithoutFooter(blocked: option.hasSuffix("-cover"), layout: layout)
            }
            else if option == "--check-card-event-retries" { fixture.testQuestionWithoutFooter(layout: .eventRetries) }
            else if option == "--check-card-retries" { fixture.testQuestionWithoutFooter(layout: .retries) }
            else if option.hasPrefix("--check-card-clearance") {
                fixture.testQuestionWithoutFooter(blocked: option.hasSuffix("-cover"), layout: .clearance)
            }
            else if option.hasPrefix("--check-card-drag-series") {
                fixture.testQuestionWithoutFooter(blocked: option.hasSuffix("-cover"), layout: .series)
            }
            else if option.hasPrefix("--check-card-race") {
                fixture.testQuestionWithoutFooter(slow: option.contains("slow"), blocked: option.hasSuffix("-cover"), race: option.contains("missing") ? "missing" : "mismatch")
            }
            else if option.hasPrefix("--check-card-ancestor-burst") {
                fixture.testQuestionWithoutFooter(transientHit: true, blocked: option.hasSuffix("-cover"), exhausted: true)
            }
            else if option.hasPrefix("--check-persistent-ancestor") {
                fixture.testQuestionWithoutFooter(transientHit: true, blocked: option.hasSuffix("-cover"), extraHit: true)
            }
            else if option == "--check-move-delivery" { fixture.testResizeDuringDelivery(firstEvent: true, move: true) }
            else if option == "--check-card-footer" { fixture.testQuestionWithoutFooter(high: true) }
            else if option == "--check-question-drag" { fixture.testQuestionWithoutFooter(drag: true) }
            else if option == "--check-window-delivery" { fixture.testResizeDuringDelivery() }
            else if option == "--check-first-resize" { fixture.testResizeDuringDelivery(firstEvent: true) }
            else if option == "--check-window-shrink" { fixture.testShrinkWhileReading() }
            else if option.hasPrefix("--check-continuous") { fixture.testContinuousResize(covered: option.hasSuffix("-cover")) }
            else if option == "--check-question-refresh" { fixture.testQuestionWithoutFooter(transientHit: true) }
            else if option.hasPrefix("--check-model-missing") { fixture.testModelRefresh(covered: option.hasSuffix("-cover"), missing: true) }
            else if option.hasPrefix("--check-model-refresh") { fixture.testModelRefresh(covered: option.hasSuffix("-cover")) }
            else { fixture.testPresentationPass(String(option.dropFirst(8))) }
            return
        }
        if let name = CommandLine.arguments.dropFirst().first, let scenario = ComposerWindowFixture.DriftCase(rawValue: name) {
            fixture.testDrift(scenario)
            return
        }
        if CommandLine.arguments.contains("--window-origin") {
            fixture.testWindowOrigin()
            return
        }
        if CommandLine.arguments.contains("--ring-return") {
            fixture.testRingReturn()
            return
        }
        if CommandLine.arguments.contains("--ambiguous-model") {
            fixture.testAmbiguousModel()
            return
        }
        if CommandLine.arguments.contains("--question-card") {
            fixture.testQuestionWithoutFooter()
            return
        }
        if CommandLine.arguments.contains("--menu-coverage") {
            fixture.testRecovery(model: false, x: 420)
            fixture.testMenuCoverage()
            fixture.testMenuCoversRetainedPosition()
            fixture.testMenuEventCoverage()
            return
        }
        if verifyVisibilityDeadline {
            fixture.testRecovery(model: false, x: 420)
            fail("The hidden panel unexpectedly passed the visibility deadline")
        }
        fixture.testRecovery(model: true, x: 328, lateLayout: .notification)
        fixture.testRecovery(model: false, x: 420, lateLayout: .noNotification)
        fixture.testRecovery(model: true, x: 328, lateLayout: .noNotification, revealDelay: 3.25)
        for iteration in 0..<10 {
            fixture.testRecovery(model: iteration % 2 != 0, x: iteration % 2 == 0 ? 420 : 328)
        }
        fixture.testSidebarCoverage()
        fixture.testWindowResize()
        fixture.close()
        let origin = ComposerWindowFixture(screen: screen)
        origin.testWindowOrigin()
        origin.close()
        let model = ComposerWindowFixture(screen: screen)
        model.testRingReturn()
        model.testAmbiguousModel()
        model.close()
        let question = ComposerWindowFixture(screen: screen)
        defer { question.close() }
        question.testQuestionWithoutFooter()
        question.close()
        let menu = ComposerWindowFixture(screen: screen)
        defer { menu.close() }
        menu.testRecovery(model: false, x: 420)
        menu.testMenuCoverage()
        menu.testMenuCoversRetainedPosition()
        menu.testMenuEventCoverage()
        menu.close()
        for scenario in ComposerWindowFixture.DriftCase.allCases {
            let drift = ComposerWindowFixture(screen: screen)
            drift.testDrift(scenario)
            drift.close()
        }
    }
}
