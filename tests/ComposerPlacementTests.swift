import Foundation

@main
struct ComposerPlacementTests {
    static func main() {
        let submit = CGRect(x: 40, y: 60, width: 80, height: 26)
        var probes = 0
        let verifiedQuestion = ComposerPlacement.questionVisibility(in: submit, application: { _ in .obstructed },
            system: { point in
                probes += 1
                return point.x == submit.midX ? .broadMainGroup : .visible
            }, stillCurrent: { true })
        precondition(verifiedQuestion == .visible && probes == 2,
                     "The app's mismatched hit must be cross-checked with the live card in system hit testing")
        let noProbe: (CGPoint) -> ComposerPlacement.ModelHit = { _ in
            preconditionFailure("A conclusive application hit must not trigger more calls")
        }
        precondition(ComposerPlacement.questionVisibility(in: submit, application: { _ in .visible },
            system: noProbe, stillCurrent: { true }) == .visible)
        precondition(ComposerPlacement.questionVisibility(in: submit, application: { _ in .sidebar },
            system: noProbe, stillCurrent: { true }) == .sidebar)
        precondition(ComposerPlacement.questionVisibility(in: submit, application: { _ in .obstructed },
            system: { _ in .sidebar }, stillCurrent: { true }) == .sidebar)
        precondition(ComposerPlacement.questionVisibility(in: submit, application: { _ in .obstructed },
            system: { _ in .broadMainGroup }, stillCurrent: { true }) == .broadMainGroup)
        precondition(ComposerPlacement.questionVisibility(in: submit, application: { _ in .obstructed },
            system: { _ in .visible }, stillCurrent: { false }) == .unavailable)

        // Even the final narrow check must require a current card and stop
        // immediately on a blocker. An ancestor alone never proves visibility.
        for last in [ComposerPlacement.ModelHit.visible, .sidebar, .obstructed, .unavailable, .broadMainGroup] {
            for current in [true, false] {
                var hits = 0
                let result = ComposerPlacement.questionVisibility(in: submit, application: { _ in .broadMainGroup },
                    system: { _ in
                        hits += 1
                        return hits < 5 ? .broadMainGroup : last
                    }, retryAncestor: { true }, stillCurrent: { current })
                precondition(result == (last == .visible && !current ? .unavailable : last))
                precondition(hits == (last == .broadMainGroup ? 6 : 5))
            }
        }

        for label in ["GPT-6 Astra High", "GPT-6.1 Sol Ultra", "6.1 Sol High", "Select model", "选择模型"] {
            precondition(ComposerPlacement.isModelButtonLabel(label), label)
        }
        for label in ["Full access", "Context usage: 7%", "Send", "", "Discuss GPT-6.1", "6", "42"] {
            precondition(!ComposerPlacement.isModelButtonLabel(label), label)
        }
        for loading in ["Loading model…", "Loading model...", "正在加载模型…", "正在載入模型…"] {
            precondition(ComposerPlacement.isModelButtonLabel(loading),
                         "The native loading model control is still an identifiable footer anchor")
        }
        for other in ["Loading…", "Loading models…", "Model unavailable", "Retry loading models", "Loading model… extra"] {
            precondition(!ComposerPlacement.isModelButtonLabel(other), "Unknown/error controls must remain ineligible")
        }
        precondition(ComposerPlacement.modelButtonIsEligible("Loading model…", isEnabled: false))
        precondition(!ComposerPlacement.modelButtonIsEligible("Loading model…", isEnabled: true))
        precondition(!ComposerPlacement.modelButtonIsEligible("Loading model…", isEnabled: nil),
                     "An unavailable disabled-state read must not authorize a temporary anchor")
        precondition(ComposerPlacement.modelButtonIsEligible("GPT-6 Astra High", isEnabled: nil),
                     "Normal model matching must not acquire an extra enabled-state dependency")
        precondition(!ComposerPlacement.modelButtonIsEligible("Full access", isEnabled: false))
        precondition(ComposerPlacement.verifiedModelContainerHit(role: "AXGroup", sameContainer: true,
            sharedDirectParent: true, mainScope: true, hidden: false, containsControls: true),
            "The current editor/model's exact visible parent is a valid container hit")
        for (sameContainer, sharedParent, mainScope, hidden, containsControls): (Bool, Bool, Bool, Bool?, Bool) in [
            (false, true, true, false, true), (true, false, true, false, true),
            (true, true, false, false, true), (true, true, true, true, true),
            (true, true, true, nil, true), (true, true, true, false, false)] {
            precondition(!ComposerPlacement.verifiedModelContainerHit(role: "AXGroup", sameContainer: sameContainer,
                sharedDirectParent: sharedParent, mainScope: mainScope, hidden: hidden, containsControls: containsControls),
                "A broad ancestor, another editor, sidebar, hidden/unknown or displaced container must not qualify")
        }
        precondition(!ComposerPlacement.verifiedModelContainerHit(role: "AXButton", sameContainer: true,
            sharedDirectParent: true, mainScope: true, hidden: false, containsControls: true),
            "An interactive overlay is not the native input container")
        let footerWindow = CGRect(x: 0, y: 0, width: 1400, height: 900)
        let footerEditor = CGRect(x: 400, y: 720, width: 900, height: 60)
        let footerRing = CGRect(x: 950, y: 810, width: 12, height: 12)
        let footerModel = CGRect(x: 990, y: 800, width: 200, height: 32)
        typealias Candidate = (frame: CGRect, pane: ComposerPlacement.Pane, kind: ComposerPlacement.AnchorKind)
        let model: Candidate = (footerModel, .main, .modelButton)
        let circle: Candidate = (footerRing, .main, .nativeRing)
        func pick(_ anchors: [Candidate], complete: Bool = true) -> Int? {
            ComposerPlacement.footerControlIndices(anchors: anchors,
                editors: [(footerEditor, .main)], in: footerWindow, scanComplete: complete)?.indicator
        }
        precondition(pick([model]) == 0, "A live model control replaces a missing ring")
        precondition(pick([model, circle]) == 1, "A restored native ring wins regardless of traversal order")
        precondition(pick([model], complete: false) == nil, "An interrupted scan cannot authorize a fallback")
        precondition(pick([]) == nil, "No current anchor means no old coordinate")
        precondition(pick([(footerModel, .secondary, .modelButton)]) == nil,
                     "A sidebar model must not become the main anchor")
        precondition(pick([(footerModel.offsetBy(dx: 0, dy: -300), .main, .modelButton)]) == nil,
                     "A model control outside the active composer footer is ineligible")
        precondition(ComposerPlacement.frame(window: footerWindow, indicator: footerModel,
            size: CGSize(width: 144, height: 28)) == CGRect(x: 838, y: 802, width: 144, height: 28))
        var coverage = ComposerPlacement.SidebarCoverage()
        coverage.completedSearch(sidebarOnly: true, at: 1)
        coverage.completedSearch(sidebarOnly: true, at: 1.1)
        precondition(!coverage.hidden, "A short composer rebuild must preserve a split-view anchor")
        coverage.completedSearch(sidebarOnly: false, at: 1.2)
        coverage.completedSearch(sidebarOnly: true, at: 4)
        precondition(!coverage.hidden, "An intervening main composer ends the run of sidebar-only searches")
        coverage.completedSearch(sidebarOnly: true, at: 4.4)
        precondition(coverage.hidden, "Repeated complete sidebar-only scans must stop retaining the old slot")
        coverage.completedSearch(sidebarOnly: false, at: 5)
        precondition(coverage.hidden, "A partial recovery cannot put the bar on top of Full access again")
        coverage.mainIsVisible()
        precondition(!coverage.hidden, "Fresh main controls and clearance restore the bar")
        coverage.noteSidebarHit()
        precondition(coverage.hidden, "A hit inside the visible side chat hides the stale slot immediately")
        var scope = ComposerPlacement.ScopePass<Int>()
        var parents = [1: 0, 2: 1, 3: 1, 4: 1, 5: 4]
        var checks = 0
        func mark(_ node: Int) -> ComposerPlacement.ScopeMark {
            checks += 1
            if node == 0 { return .root }
            if node == 4 { return .excluded }
            return .unresolved
        }
        precondition(scope.belongs(2, classify: mark, parent: { parents[$0] }))
        let firstChecks = checks
        precondition(scope.belongs(3, classify: mark, parent: { parents[$0] }))
        precondition(checks - firstChecks == 1,
            "Editor and ring must share one ownership check for their common ancestors within a pass")
        precondition(!scope.belongs(5, classify: mark, parent: { parents[$0] }),
            "A cached main ancestor cannot hide a secondary pane below it")
        parents[3] = 4
        scope.reset()
        precondition(!scope.belongs(3, classify: mark, parent: { parents[$0] }),
            "Each placement pass must revalidate scope after a chat reparenting")
        parents[8] = 9
        parents[9] = 8
        precondition(!scope.belongs(8, classify: mark, parent: { parents[$0] }),
            "A broken accessibility parent cycle must not stall placement")
        func driftMessage(dx: CGFloat, dy: CGFloat) -> String {
            ComposerPlacement.driftDiagnostic("model-moved",
                editor: CGRect(x: dx, y: dy, width: 300, height: 80),
                anchor: CGRect(x: dx + 380, y: dy + 53, width: 80, height: 20),
                live: CGRect(x: dx + 125, y: dy + 94, width: 80, height: 20),
                bar: CGRect(x: dx + 272, y: dy + 53, width: 100, height: 20))
        }
        let diagnostic = driftMessage(dx: 0, dy: 0)
        precondition(diagnostic == "Placement drift: state=model-moved anchor_x=80 anchor_y=-17 live_x=-175 live_y=24 bar_x=72 bar_y=-17")
        precondition(driftMessage(dx: -1920, dy: 1080) == diagnostic,
            "The diagnostic must be independent of display origin")
        precondition(ComposerPlacement.isContextIndicator("Context usage: 7%"))
        precondition(ComposerPlacement.isContextIndicator("上下文用量：7%"))
        precondition(!ComposerPlacement.isContextIndicator("Codex 额度剩余 7%"))
        precondition(!ComposerPlacement.isContextIndicator("Full access"),
                     "A recycled accessibility handle for the permission button cannot remain an anchor")

        let overlay = CGSize(width: 144, height: 28)
        let window = CGRect(x: 120, y: 100, width: 1200, height: 800)
        let ring = CGRect(x: 950, y: 839, width: 12, height: 12)
        let original = ComposerPlacement.frame(window: window, indicator: ring, size: overlay)
        precondition(original == CGRect(x: 798, y: 831, width: 144, height: 28))
        precondition(!ComposerPlacement.frameNeedsUpdate(
            from: CGRect(x: 798, y: 831, width: 144, height: 28),
            to: CGRect(x: 798, y: 831.5, width: 144, height: 28)),
            "Display-pixel rounding must not cause a redraw on every accessibility event")
        precondition(ComposerPlacement.frameNeedsUpdate(from: original!,
            to: CGRect(x: 808, y: 831, width: 144, height: 28)))

        let resized = CGRect(x: 120, y: 100, width: 900, height: 660)
        let reflowedRing = CGRect(x: 785, y: 692, width: 12, height: 12)
        precondition(ComposerPlacement.frame(window: resized, indicator: reflowedRing, size: overlay)
                     == CGRect(x: 633, y: 684, width: 144, height: 28))

        let tooFarLeft = CGRect(x: 150, y: 692, width: 12, height: 12)
        precondition(ComposerPlacement.frame(window: resized, indicator: tooFarLeft, size: overlay) == nil)

        let main = ComposerPlacement.pane(forDOMIdentifier: ":shell:-chat-panel")
        let side = ComposerPlacement.pane(forDOMIdentifier: "app-shell-tab-panel-right:sidechat:fixture")
        precondition(main == .main && side == .secondary)
        let sideRing = CGRect(x: 1220, y: 839, width: 12, height: 12)
        precondition(ComposerPlacement.mainIndicatorIndex([(sideRing, side), (ring, main)], in: window, rightPaneBoundary: nil) == 1)
        precondition(ComposerPlacement.mainIndicatorIndex([(sideRing, side)], in: window, rightPaneBoundary: nil) == nil)
        precondition(ComposerPlacement.mainIndicatorIndex([(sideRing, .unmarked), (ring, .unmarked)], in: window, rightPaneBoundary: nil) == 1)
        precondition(ComposerPlacement.mainIndicatorIndex([(sideRing, .unmarked)], in: window, rightPaneBoundary: 1000) == nil)
        precondition(ComposerPlacement.mainIndicatorIndex([(sideRing, .main)], in: window, rightPaneBoundary: 1000) == nil,
                     "A previously cached main marker cannot override the current side-pane boundary")
        let lowerPaneRing = CGRect(x: 710, y: 870, width: 12, height: 12)
        precondition(ComposerPlacement.mainIndicatorIndex([(lowerPaneRing, side), (ring, main)], in: window, rightPaneBoundary: nil) == 1)

        var alignment = ComposerPlacement.Alignment()
        precondition(alignment.retainedFrame(in: window, size: overlay) == nil)
        alignment.record(in: window, indicator: ring, size: overlay)
        precondition(alignment.canRetain(composerPresent: true, at: 130),
                     "A visible input must keep its quota while its context ring is rebuilt")
        precondition(alignment.canRetain(composerPresent: false, at: 130.5))
        precondition(!alignment.canRetain(composerPresent: false, at: 133),
                     "Navigating away from the composer must eventually clear its anchor")
        precondition(alignment.retainedFrame(in: window, size: overlay) == original,
                     "A chat rebuilding its ring must preserve placement without a time-based hide")
        let moved = window.offsetBy(dx: 80, dy: -20)
        precondition(alignment.retainedFrame(in: moved, size: overlay)
                     == CGRect(x: 878, y: 811, width: 144, height: 28))
        precondition(alignment.retainedFrame(in: resized, size: overlay)
                     == CGRect(x: 798, y: 691, width: 144, height: 28),
                     "Window resizing alone must not guess the input's horizontal reflow")
        precondition(!alignment.obstructionIsPersistent(at: 100))
        precondition(!alignment.obstructionIsPersistent(at: 100.2))
        precondition(alignment.obstructionIsPersistent(at: 100.5))
        alignment.record(in: window, indicator: ring, size: overlay)
        precondition(!alignment.obstructionIsPersistent(at: 200),
                     "A valid alignment must clear a previous transient obstruction")
        let compact = CGSize(width: 64, height: 28)
        alignment.record(in: window, indicator: ring, size: compact)
        precondition(alignment.retainedFrame(in: window, size: overlay)
                     == CGRect(x: 878, y: 831, width: 64, height: 28),
                     "A chat switch must preserve the compact width instead of expanding into controls")

        // A centered, maximum-width input does not resize by the side pane width.
        let fullEditor = CGRect(x: 370, y: 720, width: 700, height: 80)
        let sidebarEditor = CGRect(x: 220, y: 720, width: 500, height: 80)
        let sideEditor = CGRect(x: 850, y: 720, width: 450, height: 80)
        let inlineEditor = CGRect(x: 220, y: 400, width: 300, height: 80)
        precondition(ComposerPlacement.mainEditorIndex(
            [(sideEditor, .secondary), (inlineEditor, .unmarked), (sidebarEditor, .unmarked)],
            in: window, rightPaneBoundary: 800) == 2,
            "Side-chat focus and inline fields cannot replace the primary composer")
        var sidebarAlignment = ComposerPlacement.Alignment()
        sidebarAlignment.record(in: window, indicator: ring, size: overlay, composer: fullEditor)
        precondition(sidebarAlignment.retainedFrame(in: window, size: overlay, composer: sidebarEditor)
                     == CGRect(x: 448, y: 831, width: 144, height: 28),
                     "Opening a side chat must follow the actual input instead of subtracting the side pane width")
        let draggedEditor = CGRect(x: 230, y: 720, width: 400, height: 80)
        precondition(sidebarAlignment.retainedFrame(in: window, size: overlay, composer: draggedEditor)
                     == CGRect(x: 358, y: 831, width: 144, height: 28))
        precondition(sidebarAlignment.retainedFrame(in: window, size: overlay, composer: fullEditor) == original,
                     "Closing the side chat must return to the original input position")
        let shiftedWindow = window.offsetBy(dx: 60, dy: -30)
        let shiftedEditor = sidebarEditor.offsetBy(dx: 60, dy: -30)
        precondition(sidebarAlignment.retainedFrame(in: shiftedWindow, size: overlay, composer: shiftedEditor)
                     == CGRect(x: 508, y: 801, width: 144, height: 28),
                     "Moving a split window must follow the main input on both axes")
        precondition(ComposerPlacement.matchesComposer(
            indicator: CGRect(x: 600, y: 839, width: 12, height: 12), editor: sidebarEditor))
        precondition(!ComposerPlacement.matchesComposer(indicator: sideRing, editor: sidebarEditor),
                     "A visible context ring in the side chat must never anchor the main quota")
        precondition(!ComposerPlacement.matchesComposer(
            indicator: CGRect(x: 600, y: 910, width: 12, height: 12), editor: sidebarEditor),
            "A lower side-chat footer is outside the main composer row")

        let mainRing = CGRect(x: 600, y: 839, width: 12, height: 12)
        let editorCandidates: [(frame: CGRect, pane: ComposerPlacement.Pane)] = [
            (sideEditor, .secondary),
            (CGRect(x: 190, y: 400, width: 330, height: 80), .unmarked),
            (sidebarEditor, .unmarked),
        ]
        precondition(ComposerPlacement.mainControlIndices(
            indicators: [(sideRing, .secondary)], editors: editorCandidates,
            in: window, rightPaneBoundary: 800) == nil,
            "An incremental search cannot finish on a side-chat ring")
        let pair = ComposerPlacement.mainControlIndices(
            indicators: [(sideRing, .secondary), (mainRing, .unmarked)], editors: editorCandidates,
            in: window, rightPaneBoundary: 800)
        precondition(pair?.indicator == 1 && pair?.editor == 2,
            "A matching primary input and ring must complete recovery before scanning the transcript")
        precondition(ComposerPlacement.mainControlIndices(
            indicators: [(sideRing, .main)], editors: [(sideEditor, .main)],
            in: window, rightPaneBoundary: 800) == nil,
            "The divider must exclude a stale main marker even on the early return path")
        precondition(ComposerPlacement.mainControlIndices(
            indicators: [(mainRing, .unmarked)], editors: [(inlineEditor, .unmarked)],
            in: window, rightPaneBoundary: nil) == nil,
            "An inline edit field cannot complete composer recovery")

        // A chat switch replaces every AX handle but preserves its structural route.
        let tree = [10: [11, 12], 12: [13, 14], 14: [15]]
        let path = ComposerPlacement.TreePath(childIndices: [1, 1])
        precondition(path.resolve(from: 10, children: { tree[$0] ?? [] }, isAllowed: { _ in true }) == 14,
            "The cached route must find a rebuilt container without scanning its transcript")
        precondition(path.resolve(from: 10, children: { tree[$0] ?? [] }, isAllowed: { $0 != 12 }) == nil,
            "A route redirected into a secondary pane must be rejected")
        precondition(path.resolve(from: 10, children: { $0 == 10 ? [11] : [] }, isAllowed: { _ in true }) == nil,
            "A changed tree must fall back safely when a cached child index disappears")
        let region = CGRect(x: window.minX, y: 700, width: window.width, height: 200)
        precondition(!ComposerPlacement.intersectsComposerRegion(
            CGRect(x: 220, y: 200, width: 600, height: 300), region: region),
            "The fast recovery pass must prune message subtrees above the input")
        precondition(ComposerPlacement.intersectsComposerRegion(sidebarEditor, region: region))
        precondition(ComposerPlacement.intersectsComposerRegion(window, region: region),
            "A window-sized container must remain traversable")
        precondition(ComposerPlacement.intersectsComposerRegion(nil, region: region),
            "Missing group geometry must not hide a valid nested composer")
        let liveRing = CGRect(x: 673, y: 855, width: 16, height: 17)
        let liveEditor = CGRect(x: 369, y: 800, width: 582, height: 40)
        let overlappingEditor = CGRect(x: 220, y: 800, width: 596, height: 80)
        precondition(!ComposerPlacement.matchesComposer(indicator: liveRing, editor: overlappingEditor),
            "A ring inside an overlapping textarea cannot be that editor's footer")
        let livePair = ComposerPlacement.mainControlIndices(
            indicators: [(liveRing, .unmarked)],
            editors: [(overlappingEditor, .unmarked), (liveEditor, .unmarked)],
            in: CGRect(x: 0, y: 20, width: 1512, height: 920), rightPaneBoundary: nil)
        precondition(livePair?.editor == 1,
            "An overlapping textarea must not displace the real composer or move its retained quota")
        let card = CGRect(x: 402, y: 625, width: 737, height: 259)
        let cardWindow = CGRect(x: 0, y: 24, width: 1512, height: 871)
        let answer = CGRect(x: 443, y: 844, width: 373, height: 36)
        let fallbackSizes = [overlay, CGSize(width: 103, height: 28), compact]
        precondition(ComposerPlacement.preferredSizes(fallbackSizes, composerWidth: 737).first == overlay)
        precondition(ComposerPlacement.preferredSizes(fallbackSizes, composerWidth: 518).first?.width == 103,
            "A wide side chat must shorten the reset date even before a native control is covered")
        precondition(ComposerPlacement.preferredSizes(fallbackSizes, composerWidth: 360).first == compact)
        precondition(ComposerPlacement.preferredSizes(fallbackSizes, composerWidth: 470,
            previousWidth: compact.width).first == compact,
            "Small divider jitter must not repeatedly expand and collapse the bar")
        precondition(ComposerPlacement.preferredSizes(fallbackSizes, composerWidth: 520,
            previousWidth: compact.width).first?.width == 103)
        let insetComposer = CGRect(x: 500, y: 780, width: 737, height: 100)
        let crowdedRing = CGRect(x: 600, y: 854, width: 16, height: 17)
        let crowdedSizes = ComposerPlacement.normalSizes(fallbackSizes, composer: insetComposer, indicator: crowdedRing)
        precondition(crowdedSizes.first == compact,
            "Physical window space cannot be borrowed from outside the main input")
        precondition(ComposerPlacement.normalSizes(fallbackSizes, composer: insetComposer,
            indicator: CGRect(x: 560, y: 854, width: 16, height: 17)).isEmpty)
        let questionRing = CGRect(x: 834, y: 854, width: 17, height: 17)
        let knownAnswer = CGRect(x: 418, y: 843, width: 412, height: 36)
        for size in fallbackSizes {
            let candidate = ComposerPlacement.frame(window: cardWindow, indicator: questionRing, size: size)!
            precondition(!ComposerPlacement.avoidsInputs(candidate, inputs: [knownAnswer]),
                "A hit-test miss must not restore the bar over a still-visible answer field")
            precondition(ComposerPlacement.avoidsInputs(candidate,
                inputs: [CGRect(x: 389, y: 799, width: 713, height: 40)]),
                "Replacing the answer field with the ordinary input must allow immediate restoration")
        }
        let aboveCard = ComposerPlacement.alternativeFrame(in: cardWindow, card: card,
            sizes: fallbackSizes, occupied: [answer])
        precondition(aboveCard == CGRect(x: 987, y: 589, width: 144, height: 28),
            "A blocked footer must get a full quota bar above the card, without covering the answer")
        let aboveText = CGRect(x: 402, y: 580, width: 737, height: 40)
        let question = CGRect(x: 414, y: 633, width: 500, height: 24)
        let closeButton = CGRect(x: 1100, y: 633, width: 28, height: 28)
        let occupied = [answer, aboveText, question, closeButton]
        let insideCard = ComposerPlacement.alternativeFrame(in: cardWindow, card: card,
            sizes: fallbackSizes, occupied: occupied)
        precondition(insideCard != nil && card.contains(insideCard!))
        precondition(occupied.allSatisfy { !$0.insetBy(dx: -4, dy: -4).intersects(insideCard!) },
            "Fallback placement must avoid question text, buttons, and editable areas")
        precondition(ComposerPlacement.alternativeFrame(in: cardWindow, card: card,
            sizes: fallbackSizes, occupied: [card.insetBy(dx: 0, dy: -50)]) == nil,
            "A fully occupied card must never be treated as blank space")
        let narrowCard = CGRect(x: 700, y: 400, width: 85, height: 200)
        let narrowAlternative = ComposerPlacement.alternativeFrame(in: cardWindow, card: narrowCard,
            sizes: fallbackSizes, occupied: [])
        precondition(narrowAlternative?.width == compact.width)
        precondition(narrowAlternative!.maxX <= narrowCard.maxX && narrowAlternative!.minX >= narrowCard.minX,
            "The fallback must stay in the main card's column even with a side chat open")
        let shiftedCard = card.offsetBy(dx: -176, dy: -40)
        let shiftedAlternative = ComposerPlacement.alternativeFrame(in: cardWindow, card: shiftedCard,
            sizes: fallbackSizes, occupied: [answer.offsetBy(dx: -176, dy: -40)])
        precondition(shiftedAlternative == aboveCard!.offsetBy(dx: -176, dy: -40))

        var alternativeAlignment = ComposerPlacement.Alignment()
        alternativeAlignment.record(in: cardWindow, indicator: liveRing, size: overlay,
            composer: liveEditor, overlay: aboveCard, surface: card)
        let narrowedCard = CGRect(x: card.minX, y: card.minY, width: 518, height: card.height)
        let retainedNarrow = alternativeAlignment.retainedFrame(in: cardWindow, size: overlay,
            composer: liveEditor, surface: narrowedCard, contentBounds: narrowedCard, fittingSizes: fallbackSizes)
        precondition(retainedNarrow?.width == 103,
            "A rebuilding card must shrink immediately with the main pane, without waiting for its ring")
        precondition(alternativeAlignment.retainedFrame(in: cardWindow, size: overlay,
            composer: liveEditor, surface: shiftedCard) == shiftedAlternative,
            "A temporary AX rebuild must retain the alternative position instead of covering the answer")
        alternativeAlignment.record(in: cardWindow, indicator: liveRing, size: overlay, composer: liveEditor)
        precondition(alternativeAlignment.retainedFrame(in: cardWindow, size: overlay, composer: liveEditor)
            == ComposerPlacement.frame(window: cardWindow, indicator: liveRing, size: overlay),
            "Closing the card must restore the normal ring-left anchor")
        print("Composer placement tests passed")
    }
}
