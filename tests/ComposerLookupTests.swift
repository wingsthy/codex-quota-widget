import ApplicationServices
import Foundation

@main
struct ComposerLookupTests {
    static func main() {
        testModelVisibilityDuringSidebarReflow()
        testNestedEditorFooterSearch()
        let imageMetadata: [CFTypeRef] = [kAXImageRole as CFString, kCFNull!, kCFNull!, kCFNull!, kCFBooleanFalse!]
        let imageIdentity = ComposerPlacement.nativeIdentity(from:
            imageMetadata + ["Context usage: 7%" as CFString, "Context usage: 8%" as CFString])
        precondition(imageIdentity?.label == "Context usage: 7%",
                     "Combined native identity must prefer the current description to title")
        precondition(imageIdentity?.hierarchy.count == 5)
        let titleIdentity = ComposerPlacement.nativeIdentity(from:
            imageMetadata + [kCFNull!, "Context usage: 8%" as CFString])
        precondition(titleIdentity?.label == "Context usage: 8%")
        var wrongRole = imageMetadata
        wrongRole[0] = kAXStaticTextRole as CFString
        precondition(ComposerPlacement.nativeIdentity(from:
            wrongRole + ["Context usage: 7%" as CFString, kCFNull!])?.label == nil,
            "Text resembling a quota label must not become a native indicator")
        var hiddenMetadata = imageMetadata
        hiddenMetadata[4] = kCFBooleanTrue!
        let hiddenIdentity = ComposerPlacement.nativeIdentity(from:
            hiddenMetadata + ["Context usage: 7%" as CFString, kCFNull!])!
        var hiddenPass = ComposerPlacement.MetadataPass<Int>()
        hiddenPass.storeHierarchy(hiddenIdentity.hierarchy[...], for: 1)
        let nativeHidden = hiddenPass.value(for: 1, name: "AXHidden",
            batch: { _ in fatalError("Fresh hidden state must be reused by ownership checking") },
            single: { fatalError("No extra hidden query required") })
        precondition(nativeHidden.value as? Bool == true, "Batching must retain hidden flags for rejection")
        var busyNative = AXError.cannotComplete
        let busyNativeValue = AXValueCreate(.axError, &busyNative)!
        for malformed in [Array<CFTypeRef>(), imageMetadata,
                          imageMetadata + [busyNativeValue, "Context usage: 7%" as CFString]] {
            precondition(ComposerPlacement.nativeIdentity(from: malformed) == nil,
                         "Incomplete identities cannot seed metadata or become valid anchors")
        }

        var individualLabels: [String] = []
        let labels = ComposerPlacement.readButtonLabels(batch: {
            .values(["GPT-6.1 Sol Max" as CFString, "Context usage: 7%" as CFString, kCFNull!])
        }, single: { individualLabels.append($0); return nil })
        precondition(labels?.nativeLabel == "Context usage: 7%" && labels?.modelLabel == "GPT-6.1 Sol Max")
        precondition(individualLabels.isEmpty, "Supported batch must not repeat individual label reads")
        var absent = AXError.attributeUnsupported
        let absentValue = AXValueCreate(.axError, &absent)!
        let partialLabels = ComposerPlacement.readButtonLabels(batch: {
            .values([kCFNull!, absentValue, "Loading model…" as CFString])
        }, single: { individualLabels.append($0); return nil })
        precondition(partialLabels?.modelLabel == "Loading model…" && partialLabels?.nativeLabel == nil)
        precondition(individualLabels.isEmpty, "Optional unsupported attributes are not a retry trigger")
        var busyLabelError = AXError.cannotComplete
        let busyLabelValue = AXValueCreate(.axError, &busyLabelError)!
        for batch: ComposerPlacement.AttributeBatch in [.unavailable, .values([]),
            .values(["GPT-6.1 Sol Max" as CFString, busyLabelValue, kCFNull!])] {
            precondition(ComposerPlacement.readButtonLabels(batch: { batch }, single: {
                individualLabels.append($0); return nil
            }) == nil, "Busy or malformed replies must not become model candidates or add fallback reads")
        }
        precondition(individualLabels.isEmpty)
        let legacy = ComposerPlacement.readButtonLabels(batch: { .unsupported }, single: {
            individualLabels.append($0)
            return $0 == kAXTitleAttribute ? "GPT-6.1 Sol Max" as CFString : nil
        })
        precondition(legacy?.modelLabel == "GPT-6.1 Sol Max" && individualLabels == ComposerPlacement.buttonLabelAttributes,
                     "Only API-level unsupported batches use the existing three individual reads")

        precondition(ComposerPlacement.shouldCheckKnownWindow(requiresApplication: false,
            hasLayoutEvents: false, hasPositionProbe: false, isRecovery: true),
            "A composer recovery should revalidate the known main window in one batch")
        precondition(!ComposerPlacement.shouldCheckKnownWindow(requiresApplication: true,
            hasLayoutEvents: true, hasPositionProbe: true, isRecovery: true),
            "Window-change/periodic invalidation must force an application lookup even during recovery")
        precondition(!ComposerPlacement.shouldCheckKnownWindow(requiresApplication: false,
            hasLayoutEvents: false, hasPositionProbe: false, isRecovery: false),
            "Ordinary requests keep their application window check")
        precondition(ComposerPlacement.shouldCheckKnownWindow(requiresApplication: false,
            hasLayoutEvents: true, hasPositionProbe: false, isRecovery: false))
        precondition(ComposerPlacement.shouldCheckKnownWindow(requiresApplication: false,
            hasLayoutEvents: false, hasPositionProbe: true, isRecovery: false))
        var origin = CGPoint(x: -400, y: 30)
        var windowSize = CGSize(width: 1200, height: 800)
        let windowGeometry = [AXValueCreate(.cgPoint, &origin)!, AXValueCreate(.cgSize, &windowSize)!] as [CFTypeRef]
        let main: CFTypeRef = kCFBooleanTrue!, no: CFTypeRef = kCFBooleanFalse!
        precondition(ComposerPlacement.confirmedMainWindowFrame([main, no] + windowGeometry) ==
            CGRect(origin: origin, size: windowSize))
        for flags: [CFTypeRef] in [[no, no], [main, main], [kCFNull!, no], [main, kCFNull!]] {
            precondition(ComposerPlacement.confirmedMainWindowFrame(flags + windowGeometry) == nil,
                "A former main window, minimized window, or unknown flags must use the application lookup")
        }
        precondition(ComposerPlacement.confirmedMainWindowFrame([main, no] + windowGeometry.reversed()) == nil)
        precondition(ComposerPlacement.confirmedMainWindowFrame([main, no]) == nil)
        var legacyReads = 0
        func applicationFrame(_ batch: ComposerPlacement.AttributeBatch) -> CGRect? {
            ComposerPlacement.readApplicationWindowFrame(batch: { batch }, minimized: {
                legacyReads += 1
                return no
            }, geometry: {
                legacyReads += 1
                return CGRect(origin: origin, size: windowSize)
            })
        }
        precondition(applicationFrame(.values([no] + windowGeometry)) == CGRect(origin: origin, size: windowSize))
        precondition(applicationFrame(.values([main] + windowGeometry)) == nil,
            "A minimized window must remain hidden after batching")
        precondition(applicationFrame(.values([no] + windowGeometry.reversed())) == nil)
        precondition(applicationFrame(.values([no])) == nil)
        precondition(applicationFrame(.unavailable) == nil && legacyReads == 0,
            "Unavailable or malformed batches must not add blocking fallback reads")
        var optionalMissing = AXError.attributeUnsupported
        let optionalMissingValue = AXValueCreate(.axError, &optionalMissing)!
        precondition(applicationFrame(.values([optionalMissingValue] + windowGeometry)) != nil,
            "Preserve the existing application path's compatibility with unsupported AXMinimized")
        var applicationBusy = AXError.cannotComplete
        let applicationBusyValue = AXValueCreate(.axError, &applicationBusy)!
        precondition(applicationFrame(.values([applicationBusyValue] + windowGeometry)) == nil && legacyReads == 0,
            "A per-attribute communication failure must not return a partial window")
        precondition(applicationFrame(.unsupported) == CGRect(origin: origin, size: windowSize) && legacyReads == 2,
            "Only an unsupported batch API may use the original two reads")
        precondition(ComposerPlacement.readApplicationWindowFrame(batch: { .unsupported }, minimized: { main },
            geometry: { preconditionFailure("A minimized legacy window must not read geometry") }) == nil)
        var zeroApplicationWindowSize = CGSize(width: 0, height: 800)
        precondition(applicationFrame(.values([no, windowGeometry[0], AXValueCreate(.cgSize, &zeroApplicationWindowSize)!])) == nil,
            "A zero-width window must never reuse the previous valid frame")
        var access = ComposerPlacement.ReadPass()
        var requests = 0
        func request(_ error: AXError, value: Int? = nil) -> (AXError, Int?) {
            requests += 1
            return (error, value)
        }
        _ = access.perform { request(.invalidUIElement) }
        _ = access.perform { request(.attributeUnsupported) }
        precondition(!access.interrupted,
            "A detached control or unsupported attribute must allow other recovery candidates")
        let live = access.perform { request(.success, value: 42) }
        precondition(live?.value == 42)
        _ = access.perform { request(.cannotComplete) }
        for _ in 0..<100 { _ = access.perform { request(.success, value: 1) } }
        precondition(access.interrupted && requests == 4,
            "A busy app must stop the remaining cross-process reads in this pass, rather than chain their timeouts")
        access.reset()
        let recovered = access.perform { request(.success, value: 7) }
        precondition(recovered?.value == 7 && requests == 5,
            "The next placement pass must retry real reads instead of retaining a permanent busy state")

        var metadata = ComposerPlacement.MetadataPass<Int>()
        var metadataBatches = 0
        var metadataSingles = 0
        var missing = AXError.attributeUnsupported
        let missingValue = AXValueCreate(.axError, &missing)!
        var dom = ":shell:-chat-panel"
        func metadataBatch(_ names: [String]) -> ComposerPlacement.AttributeBatch {
            metadataBatches += 1
            return .values(names.map { name -> CFTypeRef in
                switch name {
                case kAXRoleAttribute: return kAXGroupRole as CFString
                case kAXParentAttribute: return "parent" as CFString
                case "AXDOMIdentifier": return dom as CFString
                case "AXHidden": return kCFBooleanTrue!
                default: return missingValue
                }
            })
        }
        func metadataSingle() -> CFTypeRef? { metadataSingles += 1; return nil }
        let role = metadata.value(for: 1, name: kAXRoleAttribute, batch: metadataBatch, single: metadataSingle)
        precondition(role.value as? String == kAXGroupRole && !role.reused)
        let hidden = metadata.value(for: 1, name: "AXHidden", batch: metadataBatch, single: metadataSingle)
        let identifier = metadata.value(for: 1, name: kAXIdentifierAttribute, batch: metadataBatch, single: metadataSingle)
        let parent = metadata.value(for: 1, name: kAXParentAttribute, batch: metadataBatch, single: metadataSingle)
        precondition(hidden.value as? Bool == true && hidden.reused && identifier.value == nil && identifier.reused)
        precondition(parent.value as? String == "parent" && metadataBatches == 1 && metadataSingles == 0,
            "One batch must serve role, parent, pane identifiers and hidden-state checks in the current pass")
        dom = "app-shell-tab-panel-right:sidechat:fixture"
        metadata.reset()
        let changed = metadata.value(for: 1, name: "AXDOMIdentifier", batch: metadataBatch, single: metadataSingle)
        precondition(ComposerPlacement.pane(forDOMIdentifier: changed.value as? String) == .secondary && metadataBatches == 2,
            "A new placement pass must re-read pane identity after reparenting into a side chat")
        _ = metadata.value(for: 1, name: kAXDescriptionAttribute, batch: metadataBatch, single: metadataSingle)
        _ = metadata.value(for: 1, name: kAXDescriptionAttribute, batch: metadataBatch, single: metadataSingle)
        precondition(metadataSingles == 2, "Labels must remain fresh even inside a metadata pass")
        metadata.reset()
        _ = metadata.value(for: 2, name: kAXRoleAttribute, batch: { _ in .unsupported }, single: { kAXGroupRole as CFString })
        let compatibleParent = metadata.value(for: 2, name: kAXParentAttribute, batch: { _ in .unsupported }, single: { "parent" as CFString })
        precondition(compatibleParent.value as? String == "parent", "Unsupported metadata batches must use individual reads")
        let malformed = metadata.value(for: 3, name: kAXRoleAttribute, batch: { _ in .values([]) }, single: {
            preconditionFailure("Malformed batches must not trigger another blocking read")
        })
        precondition(malformed.value == nil)
        var busy = AXError.cannotComplete
        let busyValue = AXValueCreate(.axError, &busy)!
        let batchDiagnostic = ComposerPlacement.batchReadDiagnostic(.success,
            names: ["AXMain", "AXMinimized"], values: [kCFBooleanTrue!, busyValue])
        precondition(batchDiagnostic.contains("api_error=0") && batchDiagnostic.contains("AXMinimized:error=-25204"),
            "Diagnostics must distinguish a successful API call with a failed attribute")
        let transportDiagnostic = ComposerPlacement.batchReadDiagnostic(.cannotComplete,
            names: ["AXMain"], values: nil)
        precondition(transportDiagnostic == "api_error=-25204 returned=none",
            "A transport failure must not be described as an attribute or geometry rejection")
        precondition(ComposerPlacement.effectiveBatchError(.success, values: [missingValue, busyValue]) == .cannotComplete,
            "A per-attribute communication error inside a successful batch must stop the remaining pass")
        precondition(ComposerPlacement.effectiveBatchError(.success, values: [missingValue, kCFNull!]) == .success,
            "Optional unsupported attributes must not disable a supported batch API")

        let normal = ComposerPlacement.ComposerRoute(
            container: .init(childIndices: [1, 2]), editor: .init(childIndices: [0]), indicator: .init(childIndices: [1, 0]))
        let question = ComposerPlacement.ComposerRoute(
            container: .init(childIndices: [1, 2]), editor: .init(childIndices: [2, 0]), indicator: .init(childIndices: [3]))
        var routes = ComposerPlacement.RouteCache()
        routes.record(normal, for: .normal)
        routes.record(question, for: .question)
        let choices = routes.candidates(preferred: .question)
        precondition(choices.map(\.route) == [question, normal],
            "A question route must not overwrite the ordinary input route even when they share a container path")
        routes.record(question, for: .question)
        precondition(routes.candidates(preferred: .normal).count == 2)
        for index in 0..<4 {
            routes.record(.init(container: .init(childIndices: [index]), editor: normal.editor, indicator: normal.indicator), for: .normal)
        }
        precondition(routes.candidates(preferred: .normal).count == 3,
            "Only two recent routes per layout may be retained")
        precondition(routes.candidates(preferred: .question).first?.route == question)
        routes.reset()
        precondition(routes.candidates(preferred: .normal).isEmpty,
            "A new app process must not inherit stale route hints")
        let partial = ComposerPlacement.ComposerRoute(container: question.container, editor: nil, indicator: nil)
        routes.record(normal, for: .normal)
        routes.record(partial, for: .question)
        precondition(routes.candidates(preferred: .question).map(\.route) == [partial, normal],
            "Temporarily unavailable leaf paths must preserve the container hint and the other layout's route")

        var containers = ComposerPlacement.ContainerPass<Int, Int>()
        let parents = [2: 1, 1: 0]
        let editor = CGRect(x: 120, y: 720, width: 560, height: 40)
        let inner = CGRect(x: 100, y: 700, width: 600, height: 120)
        let outer = CGRect(x: 50, y: 100, width: 1100, height: 750)
        var reads = 0
        func bounds(_ node: Int) -> CGRect? {
            reads += 1
            return node == 1 ? inner : outer
        }
        let broad = containers.find(for: 2, editor: 2, editorFrame: editor,
            indicator: CGRect(x: 720, y: 800, width: 16, height: 16),
            parent: { parents[$0] }, bounds: bounds, allowed: { _ in true })
        precondition(broad?.element == 0)
        let count = reads
        let nearest = containers.find(for: 2, editor: 2, editorFrame: editor,
            indicator: CGRect(x: 600, y: 800, width: 16, height: 16),
            parent: { parents[$0] }, bounds: bounds, allowed: { _ in true })
        precondition(nearest?.element == 1 && reads == count,
            "The actual ring must use the nearest container from the same pass, not the broader predicted container")
        for _ in 0..<5 {
            _ = containers.find(for: 2, editor: 2, editorFrame: editor,
                indicator: CGRect(x: 600, y: 800, width: 16, height: 16),
                parent: { parents[$0] }, bounds: bounds, allowed: { _ in true })
        }
        precondition(reads == count && containers.builds == 1,
            "Width, collision handling, diagnostics and route recording must reuse the same container lookup")
        containers.reset()
        let excluded = containers.find(for: 2, editor: 2, editorFrame: editor,
            indicator: CGRect(x: 600, y: 800, width: 16, height: 16),
            parent: { parents[$0] }, bounds: bounds, allowed: { $0 != 1 })
        precondition(excluded == nil, "A new pass must revalidate pane membership")
        containers.reset()
        _ = containers.find(for: 2, editor: 2, editorFrame: editor,
            indicator: CGRect(x: 600, y: 800, width: 16, height: 16),
            parent: { parents[$0] }, bounds: bounds, allowed: { _ in true })
        let beforeChange = reads
        _ = containers.find(for: 2, editor: 2, editorFrame: editor.offsetBy(dx: 1, dy: 0),
            indicator: CGRect(x: 600, y: 800, width: 16, height: 16),
            parent: { parents[$0] }, bounds: bounds, allowed: { _ in true })
        precondition(reads > beforeChange, "Changed editor geometry must invalidate the per-pass container snapshot")

        var point = CGPoint(x: 123.5, y: 456)
        var size = CGSize(width: 737, height: 98)
        let position = AXValueCreate(.cgPoint, &point)!
        let dimensions = AXValueCreate(.cgSize, &size)!
        var singles = 0
        var batches = 0
        func single(_ name: String) -> CFTypeRef? {
            singles += 1
            return name == kAXPositionAttribute ? position : dimensions
        }
        let actual = ComposerPlacement.readGeometry(batch: {
            batches += 1
            return .values([position, dimensions])
        }, single: single)
        precondition(actual == CGRect(origin: point, size: size) && batches == 1 && singles == 0,
            "Position and size must come from one fresh batch")
        let compatible = ComposerPlacement.readGeometry(batch: { .unsupported }, single: single)
        precondition(compatible == actual && singles == 2,
            "Unsupported batch APIs must retain the old geometry reader as a compatibility fallback")
        singles = 0
        precondition(ComposerPlacement.readGeometry(batch: { .unavailable }, single: single) == nil && singles == 0,
            "Detached controls must not trigger extra blocking reads")
        precondition(ComposerPlacement.readGeometry(batch: { .values([position, kCFNull!]) }, single: single) == nil)
        size.width = -1
        let invalidSize = AXValueCreate(.cgSize, &size)!
        precondition(ComposerPlacement.readGeometry(batch: { .values([position, invalidSize]) }, single: single) == nil)
        print("Composer lookup tests passed")
    }

    static func testNestedEditorFooterSearch() {
        let window = CGRect(x: 0, y: 0, width: 900, height: 800)
        let editor = CGRect(x: 110, y: 690, width: 680, height: 40)
        let button = CGRect(x: 660, y: 752, width: 110, height: 22)
        let editors: [(frame: CGRect, pane: ComposerPlacement.Pane)] = [(editor, .main)]
        let nested = ComposerPlacement.footerControlIndices(anchors: [], editors: editors, in: window, scanComplete: true)
        precondition(nested == nil)
        precondition(ComposerPlacement.canSearchParentFooter(completed: true, sameEditor: true, foundAnchor: false))
        let enclosing = ComposerPlacement.footerControlIndices(anchors: [(button, .main, .modelButton)],
            editors: editors, in: window, scanComplete: true)
        precondition(enclosing?.indicator == 0 && enclosing?.editor == 0, "The neighboring toolbar belongs to the same editor")
        precondition(ComposerPlacement.footerControlIndices(anchors: [(button, .secondary, .modelButton)],
            editors: editors, in: window, scanComplete: true) == nil, "Never use the sidebar toolbar")
        precondition(!ComposerPlacement.canSearchParentFooter(completed: false, sameEditor: true, foundAnchor: false))
        precondition(!ComposerPlacement.canSearchParentFooter(completed: true, sameEditor: false, foundAnchor: false))
        precondition(!ComposerPlacement.canSearchParentFooter(completed: true, sameEditor: true, foundAnchor: true))

        var sharedBudget = ComposerPlacement.FooterSearchBudget()
        for _ in 0..<80 { precondition(sharedBudget.take(at: 100)) }
        precondition(!sharedBudget.take(at: 100), "Parent scans do not receive another node budget")
        var timed = ComposerPlacement.FooterSearchBudget()
        precondition(timed.take(at: 100) && !timed.take(at: 100.061), "Ancestor scans share one deadline")
    }

    private static func testModelVisibilityDuringSidebarReflow() {
        let model = CGRect(x: 903, y: 847, width: 139, height: 28)
        typealias Hit = ComposerPlacement.ModelHit
        func check(_ replies: [Hit], pairStillCurrent: Bool, expected: Hit, validations: Int) {
            var points: [CGPoint] = []
            var revalidated = 0
            let actual = ComposerPlacement.modelVisibility(in: model, sample: { point in
                precondition(model.contains(point) && points.count < replies.count)
                points.append(point)
                return replies[points.count - 1]
            }, pairStillCurrent: {
                revalidated += 1
                return pairStillCurrent
            })
            precondition(actual == expected && revalidated == validations && points.count == replies.count)
            precondition(points.first == CGPoint(x: model.midX, y: model.midY))
            if points.count >= 2 {
                precondition(points[1].x < model.midX, "The second point must be on the button toward the quota gap")
            }
            if points.count == 3 {
                precondition(points[2].x > model.midX, "The last point must be on the other side of the button")
            }
        }
        check([.visible], pairStillCurrent: true, expected: .visible, validations: 0)
        check([.sidebar], pairStillCurrent: true, expected: .sidebar, validations: 0)
        check([.obstructed], pairStillCurrent: true, expected: .obstructed, validations: 0)
        check([.unavailable], pairStillCurrent: true, expected: .unavailable, validations: 0)
        check([.broadMainGroup, .visible], pairStillCurrent: true, expected: .visible, validations: 1)
        check([.broadMainGroup, .visible], pairStillCurrent: false, expected: .unavailable, validations: 1)
        check([.broadMainGroup, .sidebar], pairStillCurrent: true, expected: .sidebar, validations: 0)
        check([.broadMainGroup, .obstructed], pairStillCurrent: true, expected: .obstructed, validations: 0)
        check([.broadMainGroup, .broadMainGroup, .visible], pairStillCurrent: true, expected: .visible, validations: 1)
        check([.broadMainGroup, .broadMainGroup, .visible], pairStillCurrent: false, expected: .unavailable, validations: 1)
        check([.broadMainGroup, .broadMainGroup, .sidebar], pairStillCurrent: true, expected: .sidebar, validations: 0)
        check([.broadMainGroup, .broadMainGroup, .broadMainGroup], pairStillCurrent: true, expected: .broadMainGroup, validations: 0)

        typealias Location = ComposerLocator.Location
        // When the main editor has reappeared behind a previously recorded
        // coverage state, retain the result that requests a fast retry.
        guard case .modelVisibilityUnconfirmed =
            Location.modelVisibilityUnconfirmed.whileSidebarCovered(readInterrupted: false) else {
            preconditionFailure("Ambiguous model hits must keep their retry reason after sidebar coverage")
        }
        let unverified: [Location] = [.obstructed, .indicatorUnavailable, .aligned(model), .mainIndicatorUnavailable]
        for result in unverified {
            guard case .mainIndicatorUnavailable = result.whileSidebarCovered(readInterrupted: false) else {
                preconditionFailure("Coverage must suppress unverified frames and preserve explicit sidebar hits")
            }
        }
        guard case .mainIndicatorUnavailable =
            Location.modelVisibilityUnconfirmed.whileSidebarCovered(readInterrupted: true) else {
            preconditionFailure("An interrupted model check cannot trigger the fast retry path")
        }
    }
}
