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
    var accessibilityHit: NSAccessibilityElement?
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { accessibilityHit as Any? ?? self }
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
    private let locator = ComposerLocator()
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

    func testQuestionWithoutFooter() {
        let editor = composer.subviews.compactMap { $0 as? NSTextView }.first!
        host.makeFirstResponder(editor)
        let prompt = NSTextField(labelWithString: "Choose a fixture response")
        prompt.frame = CGRect(x: 22, y: 125, width: 210, height: 20)
        composer.addSubview(prompt)
        let skip = NSButton(title: "Skip", target: nil, action: nil)
        skip.frame = CGRect(x: 365, y: 15, width: 68, height: 28)
        let send = NSButton(title: "Send", target: nil, action: nil)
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
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            sidebarCheckCompleted = false
            lookupQueue.async { [self] in
                let location = locator.locate(pid: getpid(), sizes: [Self.overlaySize], trigger: trigger)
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
                            require([editor, prompt, skip, send].allSatisfy { !screen.intersects(toScreen($0)) },
                                    "The question overlay covers card content")
                        }
                        if trigger == "periodic" {
                            require(trace.contains("question=confirmed-live"), "Periodic lookup must confirm the current card: \(trace)")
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
        check(show: true, message: "A main question card without either footer anchor must remain visible")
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
                                openMenus: [AXUIElement] = []) -> Int {
        // In the covering case leave the original anchor in the AX tree.
        // The locator has to reject it based on the controls now on top.
        // Finish AppKit's layout commit before reading our own process's AX tree.
        composer.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sidebarCheckCompleted = false
        lookupQueue.async { [self] in
            let start = uptime
            let location = locator.locate(pid: getpid(), sizes: [Self.overlaySize], openMenus: openMenus,
                                          collectClearance: menuProbe != nil)
            let details = locator.recoveryTraceFields(startedAt: start)
            let waitingAllowed = locator.canWatchMissingAnchor
            DispatchQueue.main.async { [self] in
                if covered {
                    if let menuProbe {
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
            let location = locator.locate(pid: getpid(), sizes: [Self.overlaySize], trigger: trigger)
            let details = locator.recoveryTraceFields(startedAt: start)
            let searching = locator.searchInProgress
            let needsRecovery = locator.needsRecovery
            let waitForMissingAnchor = locator.canWatchMissingAnchor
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
                                            waitForMissingAnchor: waitForMissingAnchor)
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
    }
}
