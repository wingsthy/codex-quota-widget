import AppKit
import ApplicationServices

private final class IndicatorAnchor: NSView {
    var onClick: (() -> Void)?
    private var pressed = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        if pressed { onClick?() }
    }
}

private final class StatusButtonAction: NSObject {
    let overview: QuotaOverviewPopover
    init(_ overview: QuotaOverviewPopover) { self.overview = overview }
    @objc func press(_ sender: NSStatusBarButton) {
        if !overview.closeIfShown(relativeTo: sender) {
            overview.show(relativeTo: sender, preferredEdge: .minY, windowCount: 1)
        }
    }
}

@main
struct QuotaOverviewWindowTests {
    static func main() {
        do { try runTests() }
        catch { fail(error.localizedDescription) }
    }

    private static func runTests() throws {
        if CommandLine.arguments.dropFirst().first == "--first-run-select" {
            guard let mode = CommandLine.arguments.dropFirst(2).first.flatMap(QuotaDisplayMode.init(rawValue:)) else { exit(2) }
            pressDisplayChoice(mode, in: getppid())
            return
        }
        if CommandLine.arguments.dropFirst().first == "--first-run-settings" {
            let controls = setupElements(pid: getppid())
            guard let settings = controls.first(where: { $0.label == "Open System Settings…" }) else {
                fail("First run with missing permission must expose the direct settings action")
            }
            require(AXUIElementPerformAction(settings.element, kAXPressAction as CFString) == .success,
                    "Pressing the settings action must succeed")
            return
        }
        let arguments = Array(CommandLine.arguments.dropFirst())
        let app = NSApplication.shared
        let editorFixture = arguments.first == "--editor-focus" || arguments.first == "--editor-host"
        app.setActivationPolicy(editorFixture ? .regular : .accessory)
        if editorFixture { app.finishLaunching() }
        if CommandLine.arguments.contains("--first-run-picker") {
            app.finishLaunching()
            testFirstRunDisplayChoice()
            return
        }
        guard let screen = NSScreen.screens.first?.visibleFrame else { fail("A screen is required for window tests") }
        if CommandLine.arguments.contains("--nonactivating-overview") {
            testNonactivatingOverview(app, screen: screen)
            return
        }
        if arguments.first == "--status-ordering" {
            app.finishLaunching()
            testStatusWindowOrdering()
            return
        }
        if arguments.first == "--menu-opt-in" {
            app.finishLaunching()
            testMenuOptIn()
            return
        }
        if arguments.first == "--quick-overview" {
            app.finishLaunching()
            testQuickContent(screen: screen)
            return
        }
        if CommandLine.arguments.contains("--editor-host") {
            serveEditor(app, screen: screen)
            return
        }
        if arguments.first == "--editor-focus" {
            guard let result = arguments.dropFirst().first else { fail("Missing the editor focus test receipt") }
            if !arguments.contains("--external-only") { testOwnEditor(app, screen: screen) }
            if !arguments.contains("--owned-only") {
                let external = arguments.dropFirst(3).first
                try testSeparateEditor(app, screen: screen, executable: external)
            }
            try Data("passed\n".utf8).write(to: URL(fileURLWithPath: result))
            return
        }
        testNonactivatingOverview(app, screen: screen)
        app.finishLaunching()
        testMenuOptIn()
        testQuickContent(screen: screen)
        testStatusWindowOrdering()
        testMenuBarSetup()
        testFirstRunDisplayChoice()
    }

    private static func testStatusWindowOrdering() {
        let presentation = QuotaSetupPresentation()
        let status = QuotaSetupWindow(presentation: presentation) { _ in }
        let other = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 300, height: 220),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { status.close(); other.close() }
        var closed = 0
        status.onClose = { closed += 1 }
        status.showWindow(nil)
        guard let window = status.window else { fail("Status window missing") }
        require(window.level == .normal, "Status must participate in ordinary window stacking")
        waitUntil("An explicit Show status must give it keyboard focus") { window.isKeyWindow }
        other.makeKeyAndOrderFront(nil)
        waitUntil("A newly focused window must be in front of status") {
            guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            else { return false }
            let ids = info.compactMap { $0[kCGWindowNumber as String] as? Int }
            guard let front = ids.firstIndex(of: other.windowNumber),
                  let back = ids.firstIndex(of: window.windowNumber) else { return false }
            return other.isKeyWindow && front < back
        }
        require(window.isVisible && closed == 0, "Sending status behind another window must leave it open")
        status.showWindow(nil)
        waitUntil("Reopening status must bring back the same window") { window.isKeyWindow }
        sendKey("w", code: 13, to: window, modifiers: .command)
        waitUntil("Command-W must close the focused status window") { !window.isVisible }
        require(closed == 1 && other.isVisible && !presentation.statusWindowOpen, "Only status must close")
        print("Status passed normal window ordering, explicit reopen and Command-W closure")
    }

    private static func testNonactivatingOverview(_ app: NSApplication, screen: NSRect) {
        guard let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier, frontPID != getpid() else {
            fail("The background overview test needs another app in the foreground")
        }
        let composer = NSPanel(contentRect: NSRect(x: screen.midX, y: screen.midY - 50, width: 112, height: 24),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        composer.level = .floating
        composer.orderFrontRegardless()
        defer { composer.orderOut(nil) }
        let anchor = IndicatorAnchor(frame: NSRect(origin: .zero, size: composer.frame.size))
        composer.contentView = anchor
        let overview = QuotaOverviewPopover(presentation: QuotaSetupPresentation()) { _ in }
        defer { overview.close() }
        anchor.onClick = { [weak anchor] in
            guard let anchor else { return }
            if overview.isShown { overview.close() }
            else { overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 0) }
        }

        func checkEscape(from anchor: NSView, on edge: NSRectEdge, named name: String) {
            overview.show(relativeTo: anchor, preferredEdge: edge, windowCount: 0)
            waitUntil("The \(name) overview must receive keys without becoming the foreground app") {
                overview.isShown && app.keyWindow != nil
            }
            require(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID,
                    "Opening from the \(name) changed foreground \(frontPID) to \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), test pid \(getpid())")
            sendKey("\u{1b}", code: 53, to: app.keyWindow)
            waitUntil("Esc must dismiss the \(name) overview and release its key window") {
                !overview.isShown && app.keyWindow == nil
            }
            require(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID,
                    "Closing from the \(name) changed foreground \(frontPID) to \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), test pid \(getpid())")
        }

        checkEscape(from: anchor, on: .maxY, named: "composer")
        let anchorPoint = NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY)
        click(anchorPoint, in: composer)
        waitUntil("Clicking the composer indicator must open the overview") { overview.isShown && app.keyWindow != nil }
        guard let overviewWindow = app.keyWindow else { fail("The overview has no key window") }
        let startingX = overviewWindow.frame.minX
        composer.setFrameOrigin(NSPoint(x: composer.frame.minX + 40, y: composer.frame.minY))
        waitUntil("The overview must follow a moving anchor") { abs(overviewWindow.frame.minX - startingX - 40) < 1 }
        click(anchorPoint, in: composer)
        waitUntil("Clicking the same indicator must dismiss the overview") { !overview.isShown }

        let outside = NSPanel(contentRect: NSRect(x: screen.minX + 12, y: screen.minY + 12, width: 80, height: 24),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let other = IndicatorAnchor(frame: NSRect(origin: .zero, size: outside.frame.size))
        var receivedClick = false
        other.onClick = { receivedClick = true }
        outside.contentView = other
        outside.orderFrontRegardless()
        defer { outside.orderOut(nil) }
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 0)
        waitUntil("The overview must open before the outside click") { overview.isShown }
        click(NSPoint(x: other.bounds.midX, y: other.bounds.midY), in: outside)
        waitUntil("An outside click must dismiss the overview and reach its target") { !overview.isShown && receivedClick }

        composer.setFrameOrigin(NSPoint(x: screen.maxX - composer.frame.width - 8, y: screen.maxY - composer.frame.height - 8))
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 0)
        waitUntil("The overview must fit below the composer at the upper screen edge") {
            guard overview.isShown, let frame = app.keyWindow?.frame else { return false }
            return screen.contains(frame) && frame.maxY <= composer.frame.minY
        }
        overview.close()

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(statusItem) }
        guard let button = statusItem.button else { fail("The menu bar fixture must have a button") }
        button.title = "Quota Test"
        waitForMenuButton(button)
        let normalFeedback = (button.cell as? NSButtonCell)?.showsStateBy
        checkEscape(from: button, on: .minY, named: "menu bar")
        require(!button.isHighlighted && button.state == .off, "Escape must clear menu button selection")
        require((button.cell as? NSButtonCell)?.showsStateBy == normalFeedback,
                "After dismissal, right-clicks should use the original button feedback")
        let action = StatusButtonAction(overview)
        button.target = action
        button.action = #selector(StatusButtonAction.press(_:))
        withExtendedLifetime(action) {
            button.performClick(nil)
            require(overview.isShown, "First menu bar press must open")
            guard let menuPanel = app.keyWindow else { fail("The menu overview must own its key window") }
            waitUntil("The menu overview must finish revealing its content") {
                guard let visible = menuPanel.contentView?.layer?.presentation() else { return false }
                return menuPanel.alphaValue == 1 && visible.opacity == 1 && CATransform3DIsIdentity(visible.transform)
            }
            let settledFrame = menuPanel.frame
            let buttonRect = button.window!.convertToScreen(button.convert(button.bounds, to: nil))
            let menuPoint = NSPoint(x: buttonRect.midX, y: buttonRect.midY)
            overview.dismissForClick(.leftMouseDown, at: menuPoint, in: nil)
            require(overview.isShown, "The menu bar press at \(menuPoint) in \(buttonRect) must reach the button before dismissal")
            button.performClick(nil)
            require(!overview.isShown, "A system-window click followed by the second button action must leave the overview closed")
            button.performClick(nil)
            require(overview.isShown, "The next press must reopen immediately")
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            require(overview.isShown && menuPanel.isVisible && !menuPanel.ignoresMouseEvents
                    && menuPanel.alphaValue == 1 && menuPanel.frame == settledFrame,
                    "An interrupted fade-out must leave the original panel visible, interactive and anchored")
            require(button.state == .on && (button.cell as? NSButtonCell)?.showsStateBy.isEmpty == false,
                    "The menu button must stay highlighted after release while the overview is open")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                checkMenuReversal(overview, button: button, panel: menuPanel)
            }
            overview.dismissForClick(.leftMouseDown, at: NSPoint(x: buttonRect.maxX + 1, y: menuPoint.y), in: nil)
            require(!overview.isShown, "An adjacent menu bar click must dismiss the overview")
            require(!button.isHighlighted && button.state == .off, "An outside click must release menu button feedback immediately")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                require(menuPanel.isVisible && menuPanel.ignoresMouseEvents,
                        "An outside click must start the same click-through exit as pressing the button again")
            }
            waitUntil("The exit must remove the panel") { !menuPanel.isVisible }
            overview.show(relativeTo: button, preferredEdge: .minY, windowCount: 1)
            require(button.isHighlighted && button.state == .on, "The button must show selection even for a programmatic opening")
            overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 0)
            require(!button.isHighlighted && button.state == .off && overview.anchorView === anchor,
                    "Switching to the composer must clear menu selection without closing the overview")
            overview.close()
        }
        print("Background composer and menu bar overviews preserved the foreground app and handled Escape, outside clicks and anchor movement")
    }

    private static func checkMenuReversal(_ overview: QuotaOverviewPopover, button: NSStatusBarButton, panel: NSWindow) {
        guard let layer = panel.contentView?.layer else { fail("Missing menu content") }
        let frame = panel.frame
        // Slow only the fixture's layer clock so the test can interrupt a real
        // transition without depending on the display's refresh rate.
        let speed = layer.speed
        layer.speed = 0.2
        defer { layer.speed = speed }
        // A reversal may start less than a pixel from full size. Check the
        // readable phase on an uninterrupted, full-distance reveal instead.
        overview.close()
        overview.show(relativeTo: button, preferredEdge: .minY, windowCount: 1)
        waitUntil("Text should be fully readable while the opening motion gently settles") {
            guard let visible = layer.presentation() else { return false }
            return visible.opacity == 1 && visible.transform.m11 < 0.9999 && visible.transform.m11 > 0.98
        }
        waitUntil("A full reveal must settle at the original frame (expected=\(frame), actual=\(panel.frame), open=\(overview.isShown), scale=\(layer.presentation()?.transform.m11 ?? -1))") {
            guard let visible = layer.presentation() else { return false }
            return visible.opacity == 1 && CATransform3DIsIdentity(visible.transform) && panel.frame == frame
        }
        require(overview.closeIfShown(relativeTo: button), "A second press must start dismissal")
        waitUntil("The menu should shrink toward the button as it fades, without moving its window") {
            guard let visible = layer.presentation() else { return false }
            return visible.opacity < 0.65 && visible.opacity > 0.35 && visible.transform.m11 < 1 &&
                visible.transform.m11 > 0.95 && panel.frame == frame && panel.ignoresMouseEvents
        }
        guard let before = layer.presentation()?.opacity else { fail("Missing dismissal in progress") }
        overview.show(relativeTo: button, preferredEdge: .minY, windowCount: 1)
        require(overview.isShown && panel.isVisible && !panel.ignoresMouseEvents && panel.frame == frame,
                "Reversing must restore input immediately in the same window")
        CATransaction.flush()
        guard let after = layer.presentation()?.opacity else { fail("The transition lost its presentation layer") }
        require(abs(before - after) < 0.15, "Reopening must not restart from clear or jump straight to opaque")
        waitUntil("A cancelled dismissal must settle at full size without a stale close") {
            guard let visible = layer.presentation() else { return false }
            return visible.opacity == 1 && CATransform3DIsIdentity(visible.transform) && panel.isVisible && overview.isShown
        }
    }

    private static func waitForMenuButton(_ button: NSStatusBarButton) {
        waitUntil("The menu button must be on a display before its first press") {
            guard let window = button.window, window.isVisible, let screen = window.screen,
                  !window.frame.isEmpty, screen.frame.intersects(window.frame) else { return false }
            return QuotaSetupInvitation.usableMenuAnchor(window.convertToScreen(button.convert(button.bounds, to: nil)),
                                                        on: [screen.frame])
        }
    }

    private static func testMenuOptIn() {
        let menu = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(menu) }
        guard let button = menu.button else { fail("Missing menu anchor for opt-in") }
        button.title = "Quota Test"
        waitForMenuButton(button)
        let presentation = QuotaSetupPresentation()
        let now = Date().timeIntervalSince1970
        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 14, resets_at: now + 6360)
        var detailReads = 0
        let overview = QuotaOverviewPopover(presentation: presentation) { action in
            switch action {
            case .cancelComposer: presentation.cancelComposerRequest()
            case .prepareCreditDetails:
                presentation.prepareCreditDetails { id in
                    detailReads += 1
                    presentation.finishCreditDetails(id, result: .loaded([]))
                }
            default: fail("The opt-in test must not open system settings or prompt for access")
            }
        }
        defer { overview.close() }
        let reading = QuotaSnapshot(status: "ok", fetched_at: now, windows: [week],
                                    plan_type: "plus", reset_credits_available: 2)
        presentation.update(QuotaSetupOverview(trusted: false, codexActive: true, aligned: false,
                                              obstructed: false, snapshot: reading, mode: .menuBar, language: .english))
        let key = NSApp.keyWindow
        overview.prepareMenu(for: button)
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        require(presentation.openPopover == nil && overview.anchorView == nil && button.state == .off &&
                !overview.isShown && NSApp.keyWindow === key && detailReads == 0,
                "Preparing a menu must not show it, select the button, take focus or fetch credit dates")
        let prepared = NSApp.windows.filter { !$0.isVisible && $0.level == .popUpMenu && $0 is NSPanel && $0.frame.width > 0 }
            .compactMap(\.contentViewController)
        require(!prepared.isEmpty, "The hidden menu must have content ready before the first press")
        waitForMenuButton(button)
        overview.show(relativeTo: button, preferredEdge: .minY, windowCount: 1)
        waitUntil("Menu-only popover must be visible") { overview.isShown }
        let workspace = NSWorkspace.shared
        // A delayed first activation may arrive after the startup overview is visible.
        workspace.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: workspace,
                                          userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
        require(overview.isShown, "A late activation of this indicator must not close the startup overview")
        let windows = NSApp.windows.filter { $0.isVisible && $0.level == .popUpMenu && $0 is NSPanel }
        guard windows.count == 1, let window = windows.first else { fail("Expected a single menu popover") }
        require(prepared.contains { $0 === window.contentViewController },
                "The first press must reuse the prepared content")
        window.title = "Menu permission test"
        let initialFrame = window.frame
        if let screen = button.window?.screen, screen.visibleFrame.maxY < screen.frame.maxY {
            require(abs(initialFrame.maxY - (screen.visibleFrame.maxY - 8)) <= 1,
                    "The menu must start directly below the menu bar, even while the status item is sliding in")
        }
        _ = waitForContent(in: window.title, containing: ["14%"], exact: ["Show Status"])
        require(presentation.requestComposer({ false }) == .prompt, "New user requests access once")
        let pending = waitForContent(in: window.title, containing: ["Access needed", "14%"],
                                     exact: ["Open Settings", "Cancel", "Show Status"])
        guard let cancel = pending.first(where: { $0.label == "Cancel" && $0.role == kAXButtonRole }) else {
            fail("Missing cancel action while waiting")
        }
        require(AXUIElementPerformAction(cancel.element, kAXPressAction as CFString) == .success,
                "Cancel must work without touching system permissions")
        waitUntil("Cancel keeps the menu quota and clears the pending action") {
            !presentation.awaitingComposerAccess && presentation.overview.mode == .menuBar
        }
        require(window.frame == initialFrame && detailReads == 1,
                "No window jump or repeat read while requesting access (initial=\(initialFrame) current=\(window.frame) reads=\(detailReads))")
        guard let other = workspace.runningApplications.first(where: { $0.processIdentifier != getpid() }) else {
            fail("An independent application is required to simulate a foreground transition")
        }
        workspace.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: workspace,
                                          userInfo: [NSWorkspace.applicationUserInfoKey: other])
        require(!overview.isShown, "Switching to another application must dismiss the menu")
        require(!button.isHighlighted && button.state == .off, "Switching applications must release the menu button")
        presentation.showInstallTip = true
        overview.show(relativeTo: button, preferredEdge: .minY, windowCount: 1)
        _ = waitForContent(in: window.title, containing: ["Click the menu bar ring", "14%"])
        overview.close()
        overview.show(relativeTo: button, preferredEdge: .minY, windowCount: 1)
        _ = waitForContent(in: window.title, containing: ["14%"])
        require(!presentation.showInstallTip && window.frame == initialFrame, "Install tip must disappear after the first dismissal")
        print("Menu permission pending and cancellation preserved quota, layout and credit reads")
    }

    private static func testQuickContent(screen: NSRect) {
        let now = Date().timeIntervalSince1970
        let week = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10080, remaining_percent: 14, resets_at: now + 6360)
        let presentation = QuotaSetupPresentation()
        func update(_ windows: [QuotaWindow], credits: Int? = 2, cached: Bool = false) {
            let snapshot = QuotaSnapshot(status: "ok", fetched_at: now, windows: windows,
                                         plan_type: "plus", reset_credits_available: cached ? nil : credits)
            presentation.update(QuotaSetupOverview(trusted: true, codexActive: true, aligned: true, obstructed: false,
                                                  snapshot: snapshot, cached: cached, lastResetCount: cached ? credits : nil,
                                                  now: Date(timeIntervalSince1970: now),
                                                  retryAt: cached ? Date().addingTimeInterval(235) : nil,
                                                  language: .english, quotaSource: "Fixture CLI", historyEnabled: true))
        }
        update([week], credits: 1)
        let host = NSPanel(contentRect: NSRect(x: screen.midX, y: screen.midY, width: 90, height: 20),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.orderFrontRegardless()
        var composerReads = 0
        var detailReads = 0
        var failedReads = 0
        var updateClicks = 0
        func load(_ id: UUID) {
            if presentation.creditCount == 1 {
                composerReads += 1
                let expiry = Calendar.current.date(byAdding: .day, value: 8, to: Date(timeIntervalSince1970: now))!
                let credit = QuotaResetCredit(expiresAt: Int(expiry.timeIntervalSince1970), grantedAt: Int(now) - 22 * 86400)
                presentation.finishCreditDetails(id, result: .loaded([credit]))
                return
            }
            if failedReads == 0 {
                failedReads += 1
                presentation.finishCreditDetails(id, result: .failed, now: Date(timeIntervalSince1970: now))
                return
            }
            detailReads += 1
            presentation.finishCreditDetails(id, result: .loaded([QuotaResetCredit(expiresAt: 2000000000, grantedAt: 1700000000), QuotaResetCredit(expiresAt: 2100000000)]))
        }
        let fullStatus = QuotaSetupWindow(presentation: presentation) { action in
            switch action {
            case .prepareCreditDetails: presentation.prepareCreditDetails(load: load)
            case .toggleCreditDetails: presentation.toggleCreditDetails(load: load)
            default: fail("Unexpected full status action")
            }
        }
        weak var quick: QuotaOverviewPopover?
        let overview = QuotaOverviewPopover(presentation: presentation) { action in
            if case .prepareCreditDetails = action { presentation.prepareCreditDetails(load: load); return }
            if case .installUpdate = action {
                updateClicks += 1
                presentation.readyUpdate = nil
                presentation.installingUpdate = true
                return
            }
            guard case .showStatus = action else { fail("Expected the full status action") }
            quick?.close()
            fullStatus.layout(for: presentation.overview, on: host.screen)
            fullStatus.showWindow(nil)
        }
        quick = overview
        defer { overview.close(); fullStatus.close(); host.orderOut(nil) }
        presentation.prefetchCreditDetails(count: 1, load: load)
        require(composerReads == 1 && presentation.hasCreditDates, "Credits should be ready before opening the panel")
        overview.show(relativeTo: host.contentView!, preferredEdge: .maxY, windowCount: 1)
        waitUntil("Quick overview must open") { overview.isShown && NSApp.keyWindow != nil }
        guard let window = NSApp.keyWindow else { fail("Missing quick overview window") }
        window.title = "Quick quota test"
        require(composerReads == 1 && presentation.hasCreditDates,
                "The first composer click should already have the dates without starting a lookup")
        let composerSize = window.frame.size
        let essentials = ["Weekly quota", "14%", "Time remaining", "2%", "Resets in 1h 46m",
                          "14% available for the rest of this cycle", "Resets available", "Show Status"]
        let creditDetails = ["Credit 1", "Expires in 8 days", "% of validity remaining"]
        _ = waitForContent(in: window.title, containing: essentials + creditDetails, exact: ["1", "2%", "14%"])
        require(composerSize.width <= 360 && composerSize.height > 350 && composerSize.height <= 400,
                "One credit must fit below the weekly card without widening the composer")
        overview.close()
        overview.show(relativeTo: host.contentView!, preferredEdge: .maxY, windowCount: 1)
        _ = waitForContent(in: window.title, containing: creditDetails)
        update([week], credits: 1, cached: true)
        _ = waitForContent(in: window.title, containing: ["Last known resets"] + creditDetails)
        require(composerReads == 1, "Reopening and cached snapshots must reuse the credit details")
        update([week], credits: 0)
        overview.layout(windowCount: 1)
        let empty = waitForContent(in: window.title, containing: ["Resets available"], exact: ["0"])
        require(window.frame.height <= 350 && !empty.contains { $0.label.contains("Credit 1") },
                "Zero credits must remove the rows and extra space")
        update([week], credits: nil)
        _ = waitForContent(in: window.title, containing: ["Resets available", "Not provided", "14%"])
        update([week], credits: 0)
        _ = waitForContent(in: window.title, containing: ["Resets available"], exact: ["0"])
        update([week], credits: nil, cached: true)
        _ = waitForContent(in: window.title, containing: ["Resets available", "Retry around", "14%"])
        update([week], cached: true)
        _ = waitForContent(in: window.title, containing: ["Last known resets"], exact: ["2"])
        overview.close()
        update([week])
        let menu = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(menu) }
        guard let menuButton = menu.button else { fail("Missing test menu bar button") }
        menuButton.title = "Quota Test"
        waitForMenuButton(menuButton)
        overview.show(relativeTo: menuButton, preferredEdge: .minY, windowCount: 1)
        _ = waitForContent(in: window.title, containing: ["Dates unavailable", "Retry"])
        require(failedReads == 1 && detailReads == 0, "The menu must not retry on every redraw")
        // Simulate a tick after cooldown without clicking Retry or reopening the menu.
        presentation.update(presentation.overview, now: Date(timeIntervalSince1970: now + 31))
        let menuControls = waitForContent(in: window.title, containing: essentials + ["ChatGPT Plus", "Credit 1", "Credit 2", "2033", "2036", "Expires in"], exact: ["Show Status"])
        require(detailReads == 1, "The mounted menu must recover with one automatic request")
        require(!menuControls.contains { $0.role == kAXButtonRole && $0.label == "Setting" },
                "The menu bar footer should only offer Show Status")
        let menuLabels = menuControls.map(\.label).joined(separator: "\n")
        for detail in ["Composer position", "Fixture CLI", "Quota history", "Show expiration dates"] {
            require(!menuLabels.contains(detail), "Menu bar summary must leave \(detail) in Show Status")
        }
        require(window.frame.height <= 490, "A single-period menu summary should fit its content")
        require(!menuLabels.contains("Update Now"), "A pending download must not offer installation")
        presentation.readyUpdate = "4.0.1"
        let readyMenu = waitForContent(in: window.title, containing: ["Update Now", "Show Status", "Credit 1"])
        guard let install = readyMenu.first(where: { $0.role == kAXButtonRole && $0.label == "Update Now" }) else {
            fail("Verified update must be actionable directly in the menu")
        }
        require(AXUIElementPerformAction(install.element, kAXPressAction as CFString) == .success, "Update must respond")
        _ = waitForContent(in: window.title, containing: ["Updating", "Show Status"])
        require(updateClicks == 1, "Update Now should dispatch exactly once")
        presentation.installingUpdate = false
        update([week], cached: true)
        _ = waitForContent(in: window.title, containing: ["Last known resets", "Credit 1", "Credit 2", "Expires in"])
        require(detailReads == 1, "Cached dates must not trigger a network request")
        update([QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 81, resets_at: now - 1), week], credits: nil)
        overview.show(relativeTo: host.contentView!, preferredEdge: .maxY, windowCount: 2)
        let controls = waitForContent(in: window.title, containing: essentials + ["Awaiting update", "Credit 1", "Credit 2", "% of validity remaining"], exact: ["2"])
        let labels = controls.map(\.label).joined(separator: "\n")
        require(!labels.contains("81%") && !labels.contains("Composer position") && !labels.contains("Fixture CLI") && !labels.contains("Show expiration dates"),
                "Moving back to the composer must hide expired quota and detailed diagnostics")
        require(!controls.contains { $0.role == kAXButtonRole && $0.label == "Setting" },
                "The composer overview should keep its compact footer")
        guard let button = controls.first(where: { $0.role == kAXButtonRole && $0.label == "Show Status" }) else {
            fail("Missing full status button")
        }
        require(AXUIElementPerformAction(button.element, kAXPressAction as CFString) == .success, "Show status must respond")
        waitUntil("Show status must replace the quick overview with the full window") {
            !overview.isShown && fullStatus.window?.isVisible == true
        }
        let fullControls = waitForContent(in: "Indicator status", containing: ["Composer position", "Fixture CLI", "Quota history", "14%", "Show expiration dates"])
        waitUntil("Visible status must prepare the dates before a click") { detailReads == 1 }
        guard let disclosure = fullControls.first(where: { $0.label == "Show expiration dates" && $0.role == kAXButtonRole }) else { fail("Missing disclosure button") }
        require(AXUIElementPerformAction(disclosure.element, kAXPressAction as CFString) == .success, "Disclosure must open")
        let expanded = waitForContent(in: "Indicator status", containing: ["Credit 1", "Credit 2", "2033", "2036", "Granted", "Expires in", "% of validity remaining", "Hide expiration dates"])
        guard let hide = expanded.first(where: { $0.label == "Hide expiration dates" && $0.role == kAXButtonRole }) else { fail("Missing collapse button") }
        require(AXUIElementPerformAction(hide.element, kAXPressAction as CFString) == .success, "Disclosure must close")
        let collapsed = waitForContent(in: "Indicator status", containing: ["Show expiration dates"])
        require(detailReads == 1 && !collapsed.contains { $0.label.contains("Credit 1") }, "Collapse must hide dates without another request")
        require(AXUIElementPerformAction(disclosure.element, kAXPressAction as CFString) == .success, "Disclosure must reopen")
        _ = waitForContent(in: "Indicator status", containing: ["Credit 1", "2033", "Credit 2", "2036"])
        require(detailReads == 1, "Reopening must reuse the prefetched dates")
        print("Composer quota card, reset credits, menu bar details and full status passed")
    }

    private typealias Control = (element: AXUIElement, role: String, label: String)

    private static func waitForContent(in title: String, containing expected: [String], exact: [String] = []) -> [Control] {
        var result: [Control]?
        // These AX elements belong to this process. Inspect SwiftUI on its
        // main thread so layout and accessibility cannot wait on each other.
        waitUntil("Missing \(expected + exact) in \(title)") {
            if result != nil { return true }
            let controls = setupElements(windowTitle: title)
            let labels = controls.map(\.label)
            let text = labels.joined(separator: "\n")
            guard expected.allSatisfy(text.contains), exact.allSatisfy(labels.contains) else { return false }
            result = controls
            return true
        }
        return result ?? []
    }

    private static func testOwnEditor(_ app: NSApplication, screen: NSRect) {
        let host = NSWindow(contentRect: NSRect(x: screen.midX - 260, y: screen.midY - 150, width: 520, height: 300),
                            styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextField(frame: NSRect(x: 25, y: 96, width: 160, height: 24))
        host.contentView?.addSubview(editor)
        if #available(macOS 14, *) { app.activate() }
        else { app.activate(ignoringOtherApps: true) }
        host.makeKeyAndOrderFront(nil)
        host.makeMain()
        require(host.makeFirstResponder(editor), "The editor must accept focus")
        let ringFrame = NSRect(x: screen.midX, y: screen.midY - 50, width: 112, height: 24)
        let ring = NSPanel(contentRect: ringFrame, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        ring.level = .floating
        ring.orderFrontRegardless()
        let anchor = IndicatorAnchor(frame: NSRect(origin: .zero, size: ringFrame.size))
        ring.contentView = anchor
        let overview = QuotaOverviewPopover(presentation: QuotaSetupPresentation()) { _ in }
        var anchorClicks = 0
        anchor.onClick = { [weak anchor] in
            guard let anchor else { return }
            anchorClicks += 1
            if overview.isShown { overview.close() }
            else { overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2) }
        }
        defer {
            overview.close()
            ring.orderOut(nil)
            host.orderOut(nil)
        }

        waitUntil("The active editor fixture must receive the initial keyboard focus") {
            app.isActive && host.isKeyWindow && editor.currentEditor() != nil
        }
        let anchorPoint = NSPoint(x: ringFrame.width / 2, y: ringFrame.height / 2)
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("The overview must accept keyboard events") {
            guard let window = app.keyWindow else { return false }
            return overview.isShown && window !== ring && window !== host
        }
        sendKey("\u{1b}", code: 53, to: app.keyWindow)
        waitUntil("Esc must close the overview and return focus to the editor (shown=\(overview.isShown), active=\(app.isActive), key=\(app.keyWindow?.windowNumber ?? -1), editor=\(host.windowNumber))") {
            !overview.isShown && host.isKeyWindow && editor.currentEditor() != nil
        }
        sendKey("x", code: 7, to: host)
        waitUntil("The editor must accept input after closing the overview") { editor.currentEditor()?.string == "x" }

        click(anchorPoint, in: ring)
        waitUntil("A click must open the overview") { overview.isShown && app.keyWindow != nil && app.keyWindow !== host }
        click(anchorPoint, in: ring)
        waitUntil("Clicking the indicator must close the overview (shown=\(overview.isShown) focus=\(app.keyWindow?.windowNumber ?? -1) host=\(host.windowNumber) clicks=\(anchorClicks))") {
            !overview.isShown && host.isKeyWindow
        }

        let editorPoint = NSPoint(x: editor.frame.midX, y: editor.frame.midY)
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("The overview must open again") { overview.isShown && app.keyWindow !== host }
        click(editorPoint, in: host)
        waitUntil("Clicking outside the overview must close it and focus the editor") {
            !overview.isShown && host.isKeyWindow && editor.currentEditor() != nil
        }

        let alternate = NSView(frame: NSRect(x: 210, y: 145, width: 80, height: 24))
        host.contentView?.addSubview(alternate)
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("Open the first anchor before moving the overview") { overview.isShown && app.keyWindow != nil && app.keyWindow !== host }
        let initialOverviewFrame = app.keyWindow?.frame
        overview.show(relativeTo: alternate, preferredEdge: .minY, windowCount: 2)
        waitUntil("The overview must accept keys at the new anchor") {
            overview.isShown && overview.anchorView === alternate && app.keyWindow != nil && app.keyWindow !== host &&
                app.keyWindow?.frame != initialOverviewFrame
        }
        sendKey("\u{1b}", code: 53, to: app.keyWindow)
        waitUntil("Closing after an anchor change must return focus to the editor") { !overview.isShown && host.isKeyWindow }

        for y in [screen.minY + 8, screen.maxY - ringFrame.height - 8] {
            ring.setFrameOrigin(NSPoint(x: ringFrame.minX, y: y))
            overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
            waitUntil("Cocoa must keep the overview onscreen near the upper and lower screen edges") {
                guard overview.isShown, let window = app.keyWindow, window !== host, window.isVisible else { return false }
                return screen.insetBy(dx: -12, dy: -12).contains(window.frame)
            }
            overview.close()
            waitUntil("Closing must return keyboard focus to the editor") { !overview.isShown && host.isKeyWindow }
        }
        print("Overview interaction tests passed: Escape, second click, outside click, typing after dismissal, switching anchors and screen edges")
    }

    private static func serveEditor(_ app: NSApplication, screen: NSRect) {
        let host = NSWindow(contentRect: NSRect(x: screen.midX - 280, y: screen.midY - 180, width: 560, height: 370),
                            styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextField(frame: NSRect(x: 25, y: 120, width: 180, height: 24))
        host.contentView?.addSubview(editor)
        DispatchQueue.global().async {
            while let command = readLine() {
                DispatchQueue.main.sync {
                    if command == "activate" {
                        if #available(macOS 14, *) { app.activate() }
                        else { app.activate(ignoringOtherApps: true) }
                        host.makeKeyAndOrderFront(nil)
                        require(host.makeFirstResponder(editor), "The separate editor must accept focus")
                    } else if command == "type" && host.isKeyWindow && editor.currentEditor() != nil {
                        sendKey("y", code: 16, to: host)
                        waitUntil("Typing must reach the separate editor") { editor.currentEditor()?.string == "y" }
                    }
                    print("\(app.isActive) \(host.isKeyWindow) \(editor.currentEditor()?.string == "y")")
                    fflush(stdout)
                }
            }
            DispatchQueue.main.async { app.terminate(nil) }
        }
        app.run()
    }

    private static func testSeparateEditor(_ app: NSApplication, screen: NSRect, executable: String?) throws {
        let child = Process()
        let commands = Pipe(), results = Pipe()
        child.executableURL = URL(fileURLWithPath: executable ?? CommandLine.arguments[0])
        child.arguments = ["--editor-host"]
        child.standardInput = commands
        child.standardOutput = results
        try child.run()
        defer {
            try? commands.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        func ask(_ command: String) throws -> String {
            try commands.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
            return String(decoding: results.fileHandleForReading.availableData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        waitUntil("The separate editor app must initialize") {
            NSRunningApplication(processIdentifier: child.processIdentifier) != nil
        }
        if #available(macOS 14, *), let editor = NSRunningApplication(processIdentifier: child.processIdentifier) {
            app.yieldActivation(to: editor)
        }
        _ = try ask("activate")
        waitUntil("The separate fixture must become active") {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier &&
                (try? ask("state")) == "true true false"
        }

        let ring = NSPanel(contentRect: NSRect(x: screen.midX, y: screen.midY - 46, width: 112, height: 24),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        ring.level = .floating
        ring.orderFrontRegardless()
        let overview = QuotaOverviewPopover(presentation: QuotaSetupPresentation()) { _ in }
        defer { overview.close(); ring.orderOut(nil) }
        guard let anchor = ring.contentView else { fail("The indicator panel must have an anchor view") }
        overview.show(relativeTo: anchor, preferredEdge: .maxY, windowCount: 2)
        waitUntil("The overview must receive keys (shown=\(overview.isShown) active=\(app.isActive) key=\(app.keyWindow?.windowNumber ?? -1) fixture=\(child.processIdentifier) front=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1))") {
            overview.isShown && app.keyWindow != nil && app.keyWindow !== ring
        }
        guard let overviewWindow = app.keyWindow else { fail("The external editor fixture has no overview window") }
        require(NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier,
                "Opening the overview must keep the editor app in front")
        sendKey("\u{1b}", code: 53, to: overviewWindow)
        waitUntil("Esc must dismiss the nonactivating overview (shown=\(overview.isShown), key=\(app.keyWindow?.windowNumber ?? -1), front=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1))") {
            !overview.isShown && app.keyWindow !== overviewWindow
        }
        require(NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier,
                "Dismissing the overview must keep the editor app in front")
        waitUntil("Keyboard focus must return to the separate editor") { (try? ask("state")) == "true true false" }
        let restored = try ask("type")
        require(restored == "true true true", "The separate editor must retain focus and accept input: \(restored)")
        print("Overview keeps the other app active and returns keyboard input to its editor")
    }

    private static func testMenuBarSetup() {
        guard AXIsProcessTrusted() else {
            fail("Status window interaction not run: this fixture has no Accessibility access")
        }
        let now = Date().timeIntervalSince1970
        let reading = QuotaSnapshot(status: "ok", fetched_at: now,
            windows: [QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 64, resets_at: now + 1800)])
        func overview(_ mode: QuotaDisplayMode) -> QuotaSetupOverview {
            QuotaSetupOverview(trusted: false, codexActive: false, aligned: false, obstructed: false,
                               snapshot: reading, mode: mode, language: .english)
        }
        let presentation = QuotaSetupPresentation()
        presentation.update(overview(.composer))
        var creditLoads = 0
        var modeChanges = 0
        let setup = QuotaSetupWindow(presentation: presentation) { action in
            switch action {
            case .prepareCreditDetails:
                presentation.prepareCreditDetails { _ in creditLoads += 1 }
            case .displayMode(.menuBar):
                modeChanges += 1
                presentation.update(overview(.menuBar))
            default: fail("Unexpected status window action: \(action)")
            }
        }
        defer { setup.close() }
        setup.layout(for: presentation.overview, on: NSScreen.screens.first)
        setup.showWindow(nil)
        waitUntil("The independent status window must be visible") { setup.window?.isVisible == true }
        waitUntil("Opening status must prepare reset details before the button is pressed") { creditLoads == 1 }
        require(modeChanges == 0, "Preparing reset details must not change the display mode")
        var pressed = false
        DispatchQueue.global().async {
            let controls = setupElements()
            require(controls.contains { $0.label == "Enable Accessibility…" && $0.role == kAXButtonRole },
                         "First-run status must show the Accessibility action")
            guard let menu = controls.first(where: { $0.label == "Menu bar only" && $0.role == kAXButtonRole }) else {
                fail("First-run status must offer menu bar only")
            }
            DispatchQueue.main.async {
                // In this fixture the Accessibility client and SwiftUI view
                // share a process, so the press must run on the UI thread.
                let result = AXUIElementPerformAction(menu.element, kAXPressAction as CFString)
                require(result == .success, "The displayed menu bar choice must be actionable")
                pressed = true
            }
        }
        waitUntil("The displayed choice must enter menu bar mode") { pressed && presentation.overview.status == .menuBarOnly }
        require(presentation.overview.hasUsableQuota && presentation.overview.readingLabel == "Available",
                "Switching to menu bar mode must keep the existing quota")
        var statusUpdated = false
        // Let SwiftUI publish the new accessibility tree after the button action.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            DispatchQueue.global().async {
                let labels = setupElements().map(\.label)
                require(labels.contains("Available") && labels.contains("Optional") && !labels.contains("Enable Accessibility…"),
                             "Menu bar mode must show a readable quota with optional Accessibility")
                DispatchQueue.main.async { statusUpdated = true }
            }
        }
        waitUntil("The status window must reflect menu bar mode") { statusUpdated }
        require(modeChanges == 1 && creditLoads == 1, "One press must only change the display mode once")
        print("First-run status offers menu bar only and keeps the current reading without calling the permission action")
    }

    private static func setupElements(pid: pid_t = getpid(), windowTitle: String = "Indicator status") -> [Control] {
        func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success ? value : nil
        }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let status = windows.first(where: { attribute($0, kAXTitleAttribute) as? String == windowTitle }) else { return [] }
        var pending = [status]
        var controls: [(element: AXUIElement, role: String, label: String)] = []
        for _ in 0..<180 {
            guard let element = pending.popLast() else { break }
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                if let label = attribute(element, key) as? String { controls.append((element, role, label)) }
            }
            pending.append(contentsOf: attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return controls
    }

    private static func pressDisplayChoice(_ mode: QuotaDisplayMode, in pid: pid_t) {
        let controls = setupElements(pid: pid).filter { $0.role == kAXRadioButtonRole || $0.role == kAXButtonRole }
        let names = Set(controls.map(\.label))
        require(QuotaDisplayMode.allCases.allSatisfy { names.contains($0.title(in: .english)) },
                     "First run must expose all three display choices directly")
        guard let choice = controls.first(where: { $0.label == mode.title(in: .english) }) else {
            fail("The chosen mode must be actionable")
        }
        require(AXUIElementPerformAction(choice.element, kAXPressAction as CFString) == .success,
                "Pressing the display mode must succeed")
    }

    private static func testFirstRunDisplayChoice() {
        guard AXIsProcessTrusted() else { fail("First-run interaction not run: this fixture has no Accessibility access") }
        let now = Date().timeIntervalSince1970
        let reading = QuotaSnapshot(status: "ok", fetched_at: now,
            windows: [QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 64, resets_at: now + 1800)])
        var trusted = true
        func overview(_ mode: QuotaDisplayMode) -> QuotaSetupOverview {
            QuotaSetupOverview(trusted: trusted, codexActive: true, aligned: true, obstructed: false,
                               snapshot: reading, mode: mode, language: .english)
        }
        let presentation = QuotaSetupPresentation()
        presentation.update(overview(.composer))
        var settingsActions = 0
        let setup = QuotaSetupWindow(presentation: presentation, firstRun: true) { action in
            switch action {
            case .displayMode(let mode): presentation.update(overview(mode))
            case .openAccessibilitySettings: settingsActions += 1
            default: fail("First-run choices must not request authorization")
            }
        }
        defer { setup.close() }
        setup.layout(for: presentation.overview, on: NSScreen.screens.first)
        setup.showWindow(nil)
        waitUntil("The first-run status window must be visible") { setup.window?.isVisible == true }

        func inspect(_ arguments: [String]) {
            // Use an external AX client so SwiftUI handles requests on its UI thread.
            let inspector = Process()
            inspector.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            inspector.arguments = arguments
            do { try inspector.run() }
            catch { fail("Could not start the Accessibility test client: \(error.localizedDescription)") }
            defer { if inspector.isRunning { inspector.terminate() } }
            waitUntil("The external Accessibility client must finish") { !inspector.isRunning }
            require(inspector.terminationReason == .exit && inspector.terminationStatus == 0,
                    "The Accessibility test client must exit successfully")
        }
        func select(_ mode: QuotaDisplayMode) {
            inspect(["--first-run-select", mode.rawValue])
            waitUntil("Selecting a first-run choice must update display mode") { presentation.overview.mode == mode }
        }

        select(.both)
        require(presentation.overview.status == .ready, "Both display modes must work when positioning is authorized")
        trusted = false
        presentation.update(overview(.both))
        require(presentation.overview.status == .permission, "The composer must still indicate missing authorization")
        inspect(["--first-run-settings"])
        require(settingsActions == 1 && presentation.overview.status == .permission && presentation.overview.hasUsableQuota,
                "Opening the settings must not grant permission, change display mode, or lose quota")
        select(.menuBar)
        require(presentation.overview.status == .menuBarOnly && presentation.overview.hasUsableQuota,
                "Menu bar only must keep the current reading without positioning permission")
        print("First-run mode and settings actions worked with missing permission and preserved the current quota")
    }

    private static func waitUntil(_ message: @autoclosure () -> String, _ check: () -> Bool) {
        let app = NSApplication.shared
        let deadline = Date().addingTimeInterval(3)
        while !check() && Date() < deadline {
            if let event = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02),
                                         inMode: .default, dequeue: true) { app.sendEvent(event) }
        }
        require(check(), message())
    }

    private static func require(_ result: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
        if !result() { fail(message()) }
    }

    private static func fail(_ message: String) -> Never {
        fputs("QuotaOverviewWindowTests: \(message)\n", stderr)
        exit(EXIT_FAILURE)
    }

    private static func sendKey(_ characters: String, code: UInt16, to window: NSWindow?, modifiers: NSEvent.ModifierFlags = []) {
        guard let window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            fail("Could not send a key to the test window")
        }
        NSApp.postEvent(event, atStart: false)
    }

    private static func click(_ point: NSPoint, in window: NSWindow) {
        for (index, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: index + 1, clickCount: 1, pressure: index == 0 ? 1 : 0) else {
                fail("Could not send a click to the test window")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }
}
