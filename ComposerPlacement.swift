import ApplicationServices
import Foundation
import OSLog
import Darwin

final class PlacementDiagnostics {
    private let capacity: Int
    private let write: (String) -> Void
    private let queue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.locator-diagnostics", qos: .utility)
    private let lock = NSLock()
    private var pending: [(String, RoutineLogPolicy.Kind?)] = []
    private var routine = RoutineLogPolicy()
    private var dropped = 0
    private var scheduled = false

    init(capacity: Int = 64, write: ((String) -> Void)? = nil) {
        precondition(capacity > 0)
        self.capacity = capacity
        let log = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "placement")
        self.write = write ?? { message in log.notice("\(message)") }
    }

    func record(_ message: String, routineKind: RoutineLogPolicy.Kind? = nil) {
        var thread: UInt64 = 0
        pthread_threadid_np(nil, &thread)
        let stamp = Int(ProcessInfo.processInfo.systemUptime * 1000)
        let line = "\(message) diagnostic_at=\(stamp) source_thread=\(String(thread, radix: 16))"
        lock.lock()
        if pending.count == capacity {
            pending.removeFirst()
            dropped += 1
        }
        pending.append((line, routineKind))
        let start = !scheduled
        scheduled = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        lock.lock()
        let batch = pending
        let lost = dropped
        pending.removeAll(keepingCapacity: true)
        dropped = 0
        lock.unlock()
        if lost > 0 { write("Placement diagnostics dropped: count=\(lost) capacity=\(capacity)") }
        for (line, kind) in batch {
            for output in routine.lines(line, kind: kind, at: ProcessInfo.processInfo.systemUptime) { write(output) }
        }
        lock.lock()
        let more = !pending.isEmpty
        if !more { scheduled = false }
        lock.unlock()
        if more { queue.async { self.drain() } }
    }
}

enum ComposerPlacement {
    struct NativeIdentity {
        let hierarchy: [CFTypeRef]
        let label: String?
    }
    static let nativeIdentityAttributes = hierarchyAttributes + [kAXDescriptionAttribute, kAXTitleAttribute]
    static func nativeIdentity(from values: [CFTypeRef]) -> NativeIdentity? {
        guard values.count == nativeIdentityAttributes.count,
              effectiveBatchError(.success, values: values) == .success else { return nil }
        let role = values[0] as? String
        let label = [kAXImageRole, kAXButtonRole].contains(role ?? "")
            ? values.suffix(2).compactMap { $0 as? String }.first(where: isContextIndicator) : nil
        return NativeIdentity(hierarchy: Array(values.prefix(hierarchyAttributes.count)), label: label)
    }

    static let buttonLabelAttributes = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
    struct ButtonLabels {
        let values: [String?]
        var nativeLabel: String? {
            [values[1], values[0]].compactMap { $0 }.first(where: ComposerPlacement.isContextIndicator)
        }
        var modelLabel: String? {
            values.compactMap { $0 }.first(where: ComposerPlacement.isModelButtonLabel)
        }
    }

    static func readButtonLabels(batch: () -> AttributeBatch,
                                 single: (String) -> CFTypeRef?) -> ButtonLabels? {
        switch batch() {
        case .values(let values):
            guard values.count == buttonLabelAttributes.count,
                  effectiveBatchError(.success, values: values) == .success else { return nil }
            return ButtonLabels(values: values.map { $0 as? String })
        case .unsupported:
            return ButtonLabels(values: buttonLabelAttributes.map { single($0) as? String })
        case .unavailable: return nil
        }
    }

    // AX timeouts on an application object do not propagate to child handles.
    // Use this as the helper process's default, including newly returned nodes.
    static let accessibilityReadTimeout: Float = 0.03

    struct ReadPass {
        private(set) var interrupted = false

        mutating func reset() { interrupted = false }

        mutating func perform<Value>(_ request: () -> (AXError, Value?)) -> (error: AXError, value: Value?)? {
            guard !interrupted else { return nil }
            let (error, value) = request()
            if error == .cannotComplete { interrupted = true }
            return (error, value)
        }
    }

    enum Pane { case main, secondary, unmarked }

    enum ScopeMark { case root, excluded, unresolved }

    struct ScopePass<Node: Hashable> {
        private var answers: [Node: Bool] = [:]

        mutating func reset() { answers.removeAll(keepingCapacity: true) }
        func knownMain(_ node: Node) -> Bool { answers[node] == true }

        mutating func belongs(_ start: Node, classify: (Node) -> ScopeMark,
                              parent: (Node) -> Node?) -> Bool {
            var current: Node? = start
            var visited = Set<Node>()
            var path: [Node] = []
            var answer = false
            walk: for _ in 0..<40 {
                guard let node = current, visited.insert(node).inserted else { break }
                if let known = answers[node] { answer = known; break }
                path.append(node)
                switch classify(node) {
                case .root: answer = true; break walk
                case .excluded: break walk
                case .unresolved: current = parent(node)
                }
            }
            for node in path { answers[node] = answer }
            return answer
        }
    }

    struct SidebarCoverage {
        private(set) var hidden = false
        private var firstMiss: TimeInterval?

        mutating func noteSidebarHit() { hidden = true }

        // Require two completed searches through the actual tree so a single
        // intermediate layout during a normal chat switch can keep its anchor.
        mutating func completedSearch(sidebarOnly: Bool, at now: TimeInterval) {
            guard sidebarOnly else { firstMiss = nil; return }
            if let firstMiss {
                if now - firstMiss >= 0.35 { hidden = true }
            } else { firstMiss = now }
        }

        mutating func mainIsVisible() { self = Self() }
    }

    // All points share one AX origin. Never include absolute screen coordinates.
    static func driftDiagnostic(_ reason: String, editor: CGRect, anchor: CGRect,
                                live: CGRect? = nil, bar: CGRect? = nil) -> String {
        var fields = ["Placement drift: state=\(reason)"]
        func append(_ name: String, x: CGFloat, y: CGFloat) {
            let dx = (x - editor.maxX).rounded()
            let dy = (y - editor.maxY).rounded()
            guard abs(dx) <= 32768, abs(dy) <= 32768 else { return }
            fields.append("\(name)_x=\(Int(dx)) \(name)_y=\(Int(dy))")
        }
        append("anchor", x: anchor.minX, y: anchor.midY)
        if let live { append("live", x: live.minX, y: live.midY) }
        if let bar { append("bar", x: bar.maxX, y: bar.midY) }
        return fields.joined(separator: " ")
    }

    struct TreePath: Hashable {
        let childIndices: [Int]

        func resolve<Node>(from root: Node, children: (Node) -> [Node],
                           isAllowed: (Node) -> Bool) -> Node? {
            guard isAllowed(root) else { return nil }
            var current = root
            for index in childIndices {
                let nodes = children(current)
                guard nodes.indices.contains(index), isAllowed(nodes[index]) else { return nil }
                current = nodes[index]
            }
            return current
        }
    }

    enum LayoutKind: String { case normal, question }

    struct ComposerRoute: Equatable {
        let container: TreePath
        let editor: TreePath?
        let indicator: TreePath?
    }

    struct RouteCache {
        private var routes: [LayoutKind: [ComposerRoute]] = [:]

        mutating func reset() { routes.removeAll() }

        mutating func record(_ route: ComposerRoute, for kind: LayoutKind) {
            routes[kind] = [route] + (routes[kind] ?? []).filter { $0 != route }.prefix(1)
        }

        func candidates(preferred: LayoutKind) -> [(kind: LayoutKind, route: ComposerRoute)] {
            let other: LayoutKind = preferred == .normal ? .question : .normal
            var result: [(kind: LayoutKind, route: ComposerRoute)] = []
            for kind in [preferred, other] {
                for route in routes[kind] ?? [] where !result.contains(where: { $0.route == route }) {
                    result.append((kind, route))
                }
            }
            return result
        }
    }

    struct ContainerCandidate<Node> {
        let element: Node
        let bounds: CGRect
    }

    // Lazily walk only as far as the requested ring requires. A provisional
    // ring may need a broader ancestor; the actual ring can still select a
    // nearer ancestor already examined in this same pass.
    struct ContainerPass<Key: Hashable, Node> {
        private struct Walk {
            let editorFrame: CGRect
            var cursor: Node
            var candidates: [ContainerCandidate<Node>] = []
            var depth = 0
            var finished = false
            var rejected = false
        }
        private var walks: [Key: Walk] = [:]
        private(set) var builds = 0

        mutating func reset() { walks.removeAll(keepingCapacity: true); builds = 0 }

        mutating func find(for key: Key, editor: Node, editorFrame: CGRect, indicator: CGRect,
                           parent: (Node) -> Node?, bounds: (Node) -> CGRect?,
                           allowed: (Node) -> Bool) -> ContainerCandidate<Node>? {
            var walk: Walk
            if let known = walks[key], known.editorFrame == editorFrame {
                walk = known
            } else {
                walk = Walk(editorFrame: editorFrame, cursor: editor)
                builds += 1
            }
            defer { walks[key] = walk }
            guard !walk.rejected else { return nil }
            if let nearest = walk.candidates.first(where: {
                $0.bounds.contains(editorFrame) && $0.bounds.contains(indicator)
            }) { return nearest }
            while !walk.finished && walk.depth < 8 {
                guard let node = parent(walk.cursor) else { walk.finished = true; break }
                guard allowed(node) else {
                    walk.rejected = true
                    walk.candidates = []
                    return nil
                }
                walk.cursor = node
                walk.depth += 1
                if let rect = bounds(node) {
                    let candidate = ContainerCandidate(element: node, bounds: rect)
                    walk.candidates.append(candidate)
                    if rect.contains(editorFrame) && rect.contains(indicator) { return candidate }
                }
            }
            return nil
        }
    }

    enum AttributeBatch {
        case values([CFTypeRef])
        case unsupported
        case unavailable
    }

    static let hierarchyAttributes = [
        kAXRoleAttribute, kAXParentAttribute, kAXIdentifierAttribute, "AXDOMIdentifier", "AXHidden"
    ]
    static let discoveryAttributes = hierarchyAttributes + [kAXPositionAttribute, kAXSizeAttribute]
    static func shouldCheckKnownWindow(requiresApplication: Bool, hasLayoutEvents: Bool,
                                       hasPositionProbe: Bool, isRecovery: Bool) -> Bool {
        !requiresApplication && (hasLayoutEvents || hasPositionProbe || isRecovery)
    }

    static let mainWindowAttributes = [kAXMainAttribute, kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute]
    static let applicationWindowAttributes = [kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute]

    static func readApplicationWindowFrame(batch: () -> AttributeBatch,
                                           minimized: () -> CFTypeRef?, geometry: () -> CGRect?) -> CGRect? {
        switch batch() {
        case .values(let values):
            guard values.count == applicationWindowAttributes.count,
                  effectiveBatchError(.success, values: values) == .success,
                  values[0] as? Bool != true else { return nil }
            // Match the legacy application lookup: AXMinimized may be absent
            // on some windows, but position and size must always be valid.
            return self.geometry(from: Array(values.suffix(2)))
        case .unsupported:
            guard minimized() as? Bool != true else { return nil }
            return geometry()
        case .unavailable: return nil
        }
    }

    static func confirmedMainWindowFrame(_ values: [CFTypeRef]) -> CGRect? {
        guard values.count == mainWindowAttributes.count,
              CFGetTypeID(values[0]) == CFBooleanGetTypeID(), CFEqual(values[0], kCFBooleanTrue),
              CFGetTypeID(values[1]) == CFBooleanGetTypeID(), CFEqual(values[1], kCFBooleanFalse) else { return nil }
        return geometry(from: Array(values.suffix(2)))
    }

    struct MetadataPass<Key: Hashable> {
        private enum Stored {
            case value(CFTypeRef)
            case unavailable
            var rawValue: CFTypeRef? {
                if case .value(let value) = self { return value }
                return nil
            }
        }
        struct Lookup {
            let value: CFTypeRef?
            let reused: Bool
        }
        private var cached: [Key: [String: Stored]] = [:]

        mutating func reset() { cached.removeAll(keepingCapacity: true) }

        func hasRole(for key: Key) -> Bool { cached[key]?[kAXRoleAttribute] != nil }

        mutating func storeHierarchy(_ values: ArraySlice<CFTypeRef>, for key: Key) {
            guard values.count == hierarchyAttributes.count else { return }
            for (attribute, value) in zip(hierarchyAttributes, values) where cached[key]?[attribute] == nil {
                let unavailable = CFGetTypeID(value) == CFNullGetTypeID() || attributeError(value) != nil
                cached[key, default: [:]][attribute] = unavailable ? .unavailable : .value(value)
            }
        }

        mutating func value(for key: Key, name: String, batch: ([String]) -> AttributeBatch,
                            single: () -> CFTypeRef?) -> Lookup {
            guard hierarchyAttributes.contains(name) else { return Lookup(value: single(), reused: false) }
            if let stored = cached[key]?[name] { return Lookup(value: stored.rawValue, reused: true) }
            switch batch(hierarchyAttributes) {
            case .values(let values):
                storeHierarchy(values[...], for: key)
            case .unsupported:
                cached[key, default: [:]][name] = single().map(Stored.value) ?? .unavailable
            case .unavailable: break
            }
            if cached[key]?[name] == nil { cached[key, default: [:]][name] = .unavailable }
            return Lookup(value: cached[key]?[name]?.rawValue, reused: false)
        }
    }

    private static func attributeError(_ value: CFTypeRef) -> AXError? {
        guard CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetType(value as! AXValue) == .axError else { return nil }
        var error = AXError.success
        guard AXValueGetValue(value as! AXValue, .axError, &error) else { return nil }
        return error
    }

    static func effectiveBatchError(_ error: AXError, values: [CFTypeRef]?) -> AXError {
        if error == .success, values?.contains(where: { attributeError($0) == .cannotComplete }) == true {
            return .cannotComplete
        }
        return error
    }

    static func batchReadDiagnostic(_ error: AXError, names: [String], values: [CFTypeRef]?) -> String {
        guard let values else { return "api_error=\(error.rawValue) returned=none" }
        let attributes = names.enumerated().map { index, name in
            guard index < values.count else { return "\(name):missing" }
            let value = values[index]
            if let failure = attributeError(value) { return "\(name):error=\(failure.rawValue)" }
            if CFGetTypeID(value) == CFNullGetTypeID() { return "\(name):null" }
            if CFGetTypeID(value) == CFBooleanGetTypeID() { return "\(name):\(value as? Bool == true)" }
            return "\(name):value"
        }.joined(separator: ",")
        return "api_error=\(error.rawValue) returned=\(values.count) attributes=[\(attributes)]"
    }

    static func readGeometry(batch: () -> AttributeBatch, single: (String) -> CFTypeRef?) -> CGRect? {
        let values: [CFTypeRef]
        switch batch() {
        case .values(let batchValues): values = batchValues
        case .unavailable: return nil
        case .unsupported:
            guard let position = single(kAXPositionAttribute), let size = single(kAXSizeAttribute) else { return nil }
            values = [position, size]
        }
        return geometry(from: values)
    }

    static func geometry(from values: [CFTypeRef]) -> CGRect? {
        guard values.count == 2, CFGetTypeID(values[0]) == AXValueGetTypeID(),
              CFGetTypeID(values[1]) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(values[0] as! AXValue, .cgPoint, &point),
              AXValueGetValue(values[1] as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func intersectsComposerRegion(_ bounds: CGRect?, region: CGRect) -> Bool {
        bounds.map { $0.intersects(region) } ?? true
    }

    struct Alignment {
        private var last: (window: CGRect, indicator: CGRect, size: CGSize, composer: CGRect?, overlay: CGRect?, surface: CGRect?)?
        private var obstructionSince: TimeInterval?
        private var missingSince: TimeInterval?

        mutating func record(in window: CGRect, indicator: CGRect, size: CGSize, composer: CGRect? = nil,
                             overlay: CGRect? = nil, surface: CGRect? = nil) {
            last = (window, indicator, size, composer, overlay, surface)
            obstructionSince = nil
            missingSince = nil
        }

        mutating func canRetain(composerPresent: Bool, at time: TimeInterval) -> Bool {
            guard last != nil else { return false }
            if composerPresent {
                missingSince = nil
                return true
            }
            guard let missingSince else {
                self.missingSince = time
                return true
            }
            return time - missingSince < 2
        }

        func retainedFrame(in window: CGRect, size: CGSize, composer: CGRect? = nil, surface: CGRect? = nil,
                           contentBounds: CGRect? = nil, fittingSizes: [CGSize]? = nil) -> CGRect? {
            guard let last else { return nil }
            if let overlay = last.overlay {
                let dx: CGFloat
                let dy: CGFloat
                if let surface, let previous = last.surface {
                    dx = surface.maxX - previous.maxX
                    dy = surface.minY - previous.minY
                } else {
                    dx = window.minX - last.window.minX
                    dy = window.maxY - last.window.maxY
                }
                var width = min(size.width, overlay.width)
                if let fittingSizes, let bounds = surface ?? contentBounds {
                    guard let fitted = ComposerPlacement.preferredSizes(fittingSizes, composerWidth: bounds.width,
                        previousWidth: overlay.width).first(where: { $0.width <= overlay.width }) else { return nil }
                    width = fitted.width
                }
                let retained = CGRect(x: overlay.maxX + dx - width, y: overlay.minY + dy,
                                      width: width, height: size.height)
                return window.contains(retained) ? retained : nil
            }
            guard let indicator = indicatorFrame(in: window, composer: composer) else { return nil }
            var retainedSize = CGSize(width: min(size.width, last.size.width), height: size.height)
            if let fittingSizes, let contentBounds {
                guard let fitted = ComposerPlacement.normalSizes(fittingSizes, composer: contentBounds,
                    indicator: indicator, previousWidth: last.size.width).first(where: { $0.width <= last.size.width }) else { return nil }
                retainedSize = fitted
            }
            return ComposerPlacement.frame(window: window, indicator: indicator, size: retainedSize)
        }

        func indicatorFrame(in window: CGRect, composer: CGRect? = nil) -> CGRect? {
            guard let last else { return nil }
            if let composer, let previous = last.composer {
                return last.indicator.offsetBy(dx: composer.maxX - previous.maxX,
                                              dy: composer.maxY - previous.maxY)
            }
            // Without a current input, only follow physical window translation.
            // Pane widths do not describe a centered composer's horizontal reflow.
            return last.indicator.offsetBy(dx: window.minX - last.window.minX,
                                          dy: window.maxY - last.window.maxY)
        }

        mutating func obstructionIsPersistent(at time: TimeInterval, grace: TimeInterval = 0.4) -> Bool {
            guard let obstructionSince else {
                self.obstructionSince = time
                return false
            }
            return time - obstructionSince >= grace
        }
    }

    static func pane(forDOMIdentifier identifier: String?) -> Pane {
        guard let identifier = identifier else { return .unmarked }
        if identifier.hasPrefix("app-shell-tab-panel-") { return .secondary }
        if identifier.hasSuffix("-chat-panel") { return .main }
        return .unmarked
    }

    static func mainIndicatorIndex(_ candidates: [(frame: CGRect, pane: Pane)],
                                   in window: CGRect, rightPaneBoundary: CGFloat?) -> Int? {
        let eligible = candidates.indices.filter { index in
            let candidate = candidates[index]
            return candidate.pane != .secondary && window.contains(candidate.frame) &&
                (rightPaneBoundary.map { candidate.frame.midX < $0 } ?? true)
        }
        return eligible.first(where: { candidates[$0].pane == .main }) ?? eligible.min { left, right in
            let a = candidates[left].frame
            let b = candidates[right].frame
            return a.midX == b.midX ? a.midY < b.midY : a.midX < b.midX
        }
    }

    static func mainEditorIndex(_ candidates: [(frame: CGRect, pane: Pane)],
                                in window: CGRect, rightPaneBoundary: CGFloat?) -> Int? {
        let eligible = candidates.indices.filter { index in
            candidates[index].pane != .secondary && window.contains(candidates[index].frame) &&
                (rightPaneBoundary.map { candidates[index].frame.midX < $0 } ?? true)
        }
        let marked = eligible.filter { candidates[$0].pane == .main }
        return (marked.isEmpty ? eligible : marked).min { left, right in
            let a = candidates[left].frame
            let b = candidates[right].frame
            return a.minX == b.minX ? a.maxY > b.maxY : a.minX < b.minX
        }
    }

    static func verifiedModelContainerHit(role: String?, sameContainer: Bool, sharedDirectParent: Bool,
                                          mainScope: Bool, hidden: Bool?, containsControls: Bool) -> Bool {
        role == kAXGroupRole && sameContainer && sharedDirectParent && mainScope &&
            hidden == false && containsControls
    }

    enum AnchorKind { case nativeRing, modelButton }

    struct FooterSearchBudget {
        private var remaining: Int
        private var deadline: TimeInterval?

        init(remaining: Int = 80, deadline: TimeInterval? = nil) {
            self.remaining = remaining
            self.deadline = deadline
        }

        func hasRoom(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            remaining > 0 && (deadline.map { now < $0 } ?? true)
        }

        mutating func take(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            guard hasRoom(at: now) else { return false }
            if deadline == nil { deadline = now + 0.06 }
            remaining -= 1
            return true
        }
    }

    static func canSearchParentFooter(completed: Bool, sameEditor: Bool, foundAnchor: Bool) -> Bool {
        completed && sameEditor && !foundAnchor
    }

    enum ModelHit {
        case visible, sidebar, obstructed, unavailable, broadMainGroup
    }

    static func modelVisibility(in bounds: CGRect, sample: (CGPoint) -> ModelHit,
                                pairStillCurrent: () -> Bool) -> ModelHit {
        let center = sample(CGPoint(x: bounds.midX, y: bounds.midY))
        guard center == .broadMainGroup else { return center }
        // During a footer rebuild the center can hit the window-sized group.
        // Require a positive hit inside the live button, and stop immediately
        // on a sidebar hit, obstruction or failed read.
        for fraction: CGFloat in [0.25, 0.75] {
            let hit = sample(CGPoint(x: bounds.minX + bounds.width * fraction, y: bounds.midY))
            if hit == .broadMainGroup { continue }
            if hit == .visible, !pairStillCurrent() { return .unavailable }
            return hit
        }
        return .broadMainGroup
    }

    static func questionVisibility(in bounds: CGRect, application: (CGPoint) -> ModelHit,
                                   system: (CGPoint) -> ModelHit, retryAncestor: () -> Bool = { false },
                                   stillCurrent: () -> Bool) -> ModelHit {
        let initial = application(CGPoint(x: bounds.midX, y: bounds.midY))
        guard initial != .visible, initial != .sidebar else { return initial }
        var verified = modelVisibility(in: bounds, sample: system, pairStillCurrent: { true })
        // Only a verified ancestor is ambiguous. Never retry a sidebar,
        // a different window, an interactive blocker or an interrupted read.
        if initial == .broadMainGroup, verified == .broadMainGroup, retryAncestor() {
            // A second center hit may still be the window. Recheck inside
            // the live button, never treating a container as proof of visibility.
            verified = modelVisibility(in: bounds, sample: system, pairStillCurrent: { true })
        }
        if verified == .visible && !stillCurrent() { return .unavailable }
        return verified
    }

    // Exact native strings from the installed composer's loading state.
    static func isModelLoadingLabel(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "...", with: "…")
        return ["loading model…", "正在加载模型…", "正在載入模型…"].contains(normalized)
    }

    static func modelButtonIsEligible(_ label: String, isEnabled: Bool?) -> Bool {
        isModelButtonLabel(label) && (!isModelLoadingLabel(label) || isEnabled == false)
    }

    static func isModelButtonLabel(_ label: String) -> Bool {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["select model", "选择模型", "選擇模型"].contains(label) || isModelLoadingLabel(label) { return true }
        return label.range(of: #"^(?:gpt[- ]?\d+(?:\.\d+)*|\d+\.\d+)(?:[ -]+[a-z][a-z0-9-]*)*(?:\s|$)"#,
                           options: .regularExpression) != nil
    }

    static func footerControlIndices(anchors: [(frame: CGRect, pane: Pane, kind: AnchorKind)],
                                     editors: [(frame: CGRect, pane: Pane)], in window: CGRect,
                                     scanComplete: Bool) -> (indicator: Int, editor: Int)? {
        // Never let traversal order make a model button outrank a live ring.
        for kind in [AnchorKind.nativeRing, .modelButton] {
            if kind == .modelButton && !scanComplete { continue }
            let indices = anchors.indices.filter { anchors[$0].kind == kind }
            if let pair = mainControlIndices(indicators: indices.map { (anchors[$0].frame, anchors[$0].pane) },
                editors: editors, in: window, rightPaneBoundary: nil) {
                return (indices[pair.indicator], pair.editor)
            }
        }
        return nil
    }

    static func isContextIndicator(_ label: String) -> Bool {
        let label = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["context usage:", "上下文用量：", "上下文使用情况：", "上下文使用情況：", "情境使用量："]
        return prefixes.contains(where: { label.hasPrefix($0) }) && label.contains("%")
    }

    static func matchesComposer(indicator: CGRect, editor: CGRect) -> Bool {
        indicator.midX >= editor.minX - 16 && indicator.midX <= editor.maxX + 16 &&
            indicator.minY >= editor.maxY - 4 && indicator.midY <= editor.maxY + 96
    }

    static func mainControlIndices(indicators: [(frame: CGRect, pane: Pane)],
                                   editors: [(frame: CGRect, pane: Pane)],
                                   in window: CGRect, rightPaneBoundary: CGFloat?) -> (indicator: Int, editor: Int)? {
        let pairs: [(indicator: Int, editor: Int)] = editors.indices.compactMap { editor in
            let matching = indicators.indices.filter {
                matchesComposer(indicator: indicators[$0].frame, editor: editors[editor].frame)
            }
            guard let index = mainIndicatorIndex(matching.map { indicators[$0] },
                in: window, rightPaneBoundary: rightPaneBoundary) else { return nil }
            return (matching[index], editor)
        }
        guard let index = mainEditorIndex(pairs.map { editors[$0.editor] },
            in: window, rightPaneBoundary: rightPaneBoundary) else { return nil }
        return pairs[index]
    }

    // Accessibility frames use a top-left screen origin.
    static func frameNeedsUpdate(from current: CGRect, to target: CGRect) -> Bool {
        // AppKit rounds window origins to display pixels. Do not repeatedly
        // move/redraw the same window for the remaining fractional difference.
        abs(current.minX - target.minX) > 1 || abs(current.minY - target.minY) > 1 ||
            current.size != target.size
    }

    static func frame(window: CGRect, indicator: CGRect, size: CGSize) -> CGRect? {
        guard !indicator.isEmpty, window.contains(indicator) else { return nil }
        let frame = CGRect(x: indicator.minX - size.width - 8,
                           y: indicator.midY - size.height / 2,
                           width: size.width, height: size.height)
        return window.contains(frame) ? frame : nil
    }

    static func alternativeFrame(in window: CGRect, card: CGRect, sizes: [CGSize],
                                 occupied: [CGRect], preferred: CGRect? = nil) -> CGRect? {
        guard window.contains(card), card.width > 16, card.height > 16 else { return nil }
        let inner = card.insetBy(dx: 8, dy: 8)
        let protected = occupied.map { $0.insetBy(dx: -4, dy: -4) }
        func clear(_ rect: CGRect) -> Bool {
            window.contains(rect) && protected.allSatisfy { !$0.intersects(rect) }
        }
        for size in sizes where size.width <= inner.width && size.height <= inner.height {
            let above = CGRect(x: inner.maxX - size.width, y: card.minY - 8 - size.height,
                               width: size.width, height: size.height)
            if let preferred, preferred.size == size,
               (inner.contains(preferred) || preferred == above), clear(preferred) { return preferred }
            if clear(above) { return above }
            // Rectangle edges define all relevant gaps; no screen-pixel guessing.
            var xs = Set([inner.minX, inner.maxX - size.width])
            var ys = Set([inner.minY, inner.maxY - size.height])
            for obstacle in occupied {
                xs.insert(obstacle.minX - size.width - 8)
                xs.insert(obstacle.maxX + 8)
                ys.insert(obstacle.minY - size.height - 8)
                ys.insert(obstacle.maxY + 8)
            }
            for y in ys.sorted() where y >= inner.minY && y + size.height <= inner.maxY {
                for x in xs.sorted(by: >) where x >= inner.minX && x + size.width <= inner.maxX {
                    let rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
                    if clear(rect) { return rect }
                }
            }
        }
        return nil
    }

    static func avoidsInputs(_ rect: CGRect, inputs: [CGRect]) -> Bool {
        inputs.allSatisfy { !$0.insetBy(dx: -4, dy: -4).intersects(rect) }
    }

    // Share the toolbar with native controls instead of waiting for overlap.
    // Restoring a larger mode needs eight extra points to avoid divider jitter.
    static func preferredSizes(_ sizes: [CGSize], composerWidth: CGFloat,
                               previousWidth: CGFloat? = nil) -> [CGSize] {
        guard composerWidth.isFinite, composerWidth > 0, let minimum = sizes.map(\.width).min() else { return [] }
        let budget = max(minimum, composerWidth * 0.22)
        return sizes.filter { size in
            size.width <= budget && (previousWidth.map { size.width <= $0 || size.width + 8 <= budget } ?? true)
        }
    }

    static func normalSizes(_ sizes: [CGSize], composer: CGRect, indicator: CGRect,
                            previousWidth: CGFloat? = nil) -> [CGSize] {
        let available = max(0, indicator.minX - 8 - (composer.minX + 8))
        return preferredSizes(sizes, composerWidth: composer.width, previousWidth: previousWidth)
            .filter { $0.width <= available }
    }
}

// Used exclusively from the placement queue. Only the focused window and
// control geometry are used. The locator never requests editor or message values.
final class ComposerLocator {
    enum Location {
        case windowUnavailable
        case indicatorUnavailable
        case mainIndicatorUnavailable
        case obstructed
        case modelVisibilityUnconfirmed
        case aligned(CGRect)

        // Both outcomes keep the overlay hidden. Preserve a model hit that
        // can be checked again promptly without clearing the coverage state.
        func whileSidebarCovered(readInterrupted: Bool) -> Self {
            if case .modelVisibilityUnconfirmed = self, !readInterrupted { return self }
            return .mainIndicatorUnavailable
        }
    }

    private struct ElementKey: Hashable {
        let element: AXUIElement
        static func == (left: Self, right: Self) -> Bool { CFEqual(left.element, right.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    // Fetch hierarchy metadata together, and reuse only within this locate().
    // Geometry, labels, values and child lists still cross the AX boundary.
    private var metadataPass = ComposerPlacement.MetadataPass<ElementKey>()
    private var scopePass = ComposerPlacement.ScopePass<ElementKey>()
    private var passReads = 0
    private var passReadMilliseconds: Double = 0
    private var passCacheHits = 0
    private var sampleCount = 0
    private var sampleMilliseconds: Double = 0
    private var sampleMaxMilliseconds: Double = 0
    private var sampleReads = 0
    private var sampleCacheHits = 0
    private var passGeometryBatches = 0
    private var passGeometryFallbacks = 0
    private var sampleGeometryBatches = 0
    private var sampleGeometryFallbacks = 0
    private var sampleContainerBuilds = 0
    private var passRouteHits = 0
    private var sampleRouteHits = 0
    private var passMetadataBatches = 0
    private var sampleMetadataBatches = 0
    private var passMetadataFallbacks = 0
    private var sampleMetadataFallbacks = 0
    private var readPass = ComposerPlacement.ReadPass()
    private var passPlacementValidated = false
    private var passWindowCalls: [String] = []
    private var passWindowReplies: [String] = []
    private var windowLookupContext = ""
    private var windowSelection = "none"
    private var passPhase = "window"
    private var passReadContext = "none"
    private var ownershipDepth: Int?
    private var passPhaseStarted: TimeInterval = 0
    private var passPhaseTimes: [String: Double] = [:]
    private var passMaxCallMilliseconds: Double = 0
    private var passMaxCallOperation = "none"
    private var passMaxCallPhase = "none"
    private var batchGeometryEnabled = true
    private var applicationWindowBatchSupported = true
    private var batchMetadataEnabled = true
    private var batchNativeIdentityEnabled = true
    private var sampleNativeIdentityBatches = 0
    private var batchButtonLabelsEnabled = true
    private var footerLabelBatchReads = 0
    private var footerLabelSingleReads = 0
    private var batchDiscoveryEnabled = true
    private var sampleDiscoveryBatches = 0
    private var lookupPID: pid_t?
    private typealias ComposerSnapshot = ComposerPlacement.ContainerCandidate<AXUIElement>
    private var containerPass = ComposerPlacement.ContainerPass<ElementKey, AXUIElement>()
    private var currentComposer: ComposerSnapshot?

    private struct RouteOrigin {
        let window: AXUIElement
        let container: AXUIElement
        let editor: AXUIElement
        let indicator: AXUIElement

        func matches(_ other: RouteOrigin) -> Bool {
            CFEqual(window, other.window) && CFEqual(container, other.container) &&
                CFEqual(editor, other.editor) && CFEqual(indicator, other.indicator)
        }
    }

    private struct RouteRecovery {
        let composer: AXUIElement?
        var editor: Editor? = nil
        var indicator: Indicator? = nil
        var source: String? = nil
    }

    private struct Indicator {
        let element: AXUIElement
        let frame: CGRect
        let pane: ComposerPlacement.Pane
        let label: String
        let readAt: TimeInterval
        var kind: ComposerPlacement.AnchorKind = .nativeRing
    }

    private struct Editor {
        let element: AXUIElement
        let frame: CGRect
        let pane: ComposerPlacement.Pane
    }

    private struct QuestionControls {
        let card: AXUIElement
        let skip: AXUIElement
        let submit: AXUIElement
        let answer: AXUIElement?
    }

    private typealias Question = (snapshot: ComposerSnapshot, actionFrame: CGRect, skipFrame: CGRect, controls: QuestionControls)

    private enum QuestionAction {
        case skip, submit
    }

    private struct Search {
        let windowFrame: CGRect
        var pending: [(element: AXUIElement, pane: ComposerPlacement.Pane)]
        let region: CGRect
        var spatialOnly = true
        let startedAt = ProcessInfo.processInfo.systemUptime
        var candidates: [Indicator] = []
        var hasSecondaryPane = false
        var sawVisibleSidebar = false
        var hasMainPane = false
        var rightPaneBoundary: CGFloat?
        var visited = 0
        var editorCandidates = 0
        var editors: [Editor] = []

        mutating func beginFullSearch(in window: AXUIElement) {
            spatialOnly = false
            pending = [(window, .unmarked)]
            candidates.removeAll()
            editorCandidates = 0
            editors.removeAll()
        }
    }

    private var cachedWindow: AXUIElement?
    private var cachedWindowFromMain = false
    private var validatedMainWindow = false
    private(set) var completedEditorScan: PlacementEditorScan?
    private enum PresentationRecheck { case ringMoved, resizing, window, changedWindow, model, missingModelHit, question }
    private var presentationRecheck: PresentationRecheck?
    private var nextPresentationCheck: TimeInterval = 0
    private var resizeDeadline: TimeInterval?
    private var questionRebindDeadline: TimeInterval?
    private var shrinkHandler: ((CGRect) -> Void)?
    private var ringBlockedGap = false
    private var windowBatchSupported = true
    private(set) var windowReadSource = "application"
    private var cachedIndicator: Indicator?
    private var cachedMainComposer: AXUIElement?
    private var routes = ComposerPlacement.RouteCache()
    private var preferredRouteKind = ComposerPlacement.LayoutKind.normal
    private var capturedRouteOrigin: RouteOrigin?
    private var capturedRouteKind: ComposerPlacement.LayoutKind?
    private var resolvedRoute: (origin: RouteOrigin, route: ComposerPlacement.ComposerRoute)?
    private var lastWindowFrame: CGRect?
    private var cachedEditor: Editor?
    private var cachedMainPane: AXUIElement?
    private var cachedDivider: AXUIElement?
    private var hasSecondaryPane = false
    private var hasMainEditor = false
    private var alignment = ComposerPlacement.Alignment()
    private var sidebarCoverage = ComposerPlacement.SidebarCoverage()
    private var passRejection: PlacementRejection?
    private var search: Search?
    private let log = DiagnosticLog(subsystem: "com.wingsthy.codex.quotaoverlay", category: "placement")
    private let diagnostics = PlacementDiagnostics()

    // Safe from any thread: reuse the existing bounded diagnostic sink only.
    func recordTrace(_ message: String, routine: Bool) {
        diagnostics.record(message, routineKind: routine ? .placementAligned : nil)
    }
    private var lastScanSummary = ""
    private var lastEditorFrame: CGRect?
    private var scopeRejections: [String: Int] = [:]
    private var recoveryStartedAt: TimeInterval?
    private var gapBlocks: [String] = []
    private var gapBlockRects: [CGRect] = []
    private var gapTrace: (points: Int, hits: Int, menuProbe: String?)?
    private var observedSidebarHit = false
    private var openMenus: [AXUIElement] = []
    private var menuFrames: [CGRect]?
    private var blockingInputs: [AXUIElement] = []
    private var blockingInputCache: [AXUIElement] = []
    private var lastGapSummary = ""
    private var alternativeSurface: AXUIElement?
    private var cachedQuestionControls: QuestionControls?
    // Only child indices are retained when the card subtree is replaced.
    private struct QuestionPath {
        let editor: ComposerPlacement.TreePath?
        let card: ComposerPlacement.TreePath?
    }
    private var questionPath: QuestionPath?
    private var questionTrace: String?
    private(set) var questionMotionDetected = false
    private(set) var questionHitUnconfirmed = false
    private var questionEditorFound = false
    private var attachmentMode = ""
    private var lastLayoutFailure = ""
    private var currentSizes: [CGSize] = []
    private var lastPlacedWidth: CGFloat?
    private var lastContextLabel: String?
    private(set) var quotaActivity = false
    private(set) var composerResizedHorizontally = false

    // A changed position is only a wake-up hint. locate() still validates the
    // window, composer, ring and free space before the panel can move.
    struct RingSample {
        let x: CGFloat
        let at: TimeInterval
    }

    var ringSample: RingSample? {
        cachedIndicator.flatMap { $0.kind == .nativeRing ? RingSample(x: $0.frame.minX, at: $0.readAt) : nil }
    }

    private var cardWatch: (bounds: CGRect, readAt: TimeInterval)?
    var anchorSampledAt: TimeInterval? { cardWatch?.readAt ?? cachedIndicator?.readAt }

    // Expose handles from the already validated pass without making any new
    // AX calls in the foreground. Background display never changes geometry.
    var backgroundSnapshot: (window: AXUIElement, editor: AXUIElement, indicator: AXUIElement,
                             windowFrame: CGRect, editorFrame: CGRect,
                             indicatorFrame: CGRect, overlayFrame: CGRect, screenWindowFrame: CGRect)? {
        guard passPlacementValidated, !readPass.interrupted, !sidebarCoverage.hidden,
              attachmentMode == "native-ring", alternativeSurface == nil,
              preferredRouteKind == .normal, cachedWindowFromMain,
              let window = cachedWindow, let editor = cachedEditor, let ring = cachedIndicator,
              let bounds = lastAlignedWindow, let overlay = lastAlignedOverlay, let screenWindowFrame else { return nil }
        return (window, editor.element, ring.element, bounds, editor.frame, ring.frame, overlay, screenWindowFrame)
    }

    var trackingQuestion: Bool { cardWatch != nil && hasVisibleTrackingAnchor }

    var hasVisibleTrackingAnchor: Bool {
        guard !sidebarCoverage.hidden else { return false }
        if cardWatch != nil { return passPlacementValidated && cachedQuestionControls != nil }
        return cachedIndicator != nil && ["native-ring", "model-button"].contains(attachmentMode)
    }

    private var nextModelScanAt: TimeInterval = 0

    enum ProbeState { case stationary, moved, detached, unavailable, revalidate }

    func probeRing(pid: pid_t) -> (sample: RingSample?, state: ProbeState) {
        guard lookupPID == pid, hasVisibleTrackingAnchor else { return (nil, .unavailable) }
        if let cardWatch, let card = cachedQuestionControls?.card {
            // Dragging just the right edge can leave the origin unchanged.
            // A stationary card needs a single IPC, no hit tests or window list.
            var values: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(card,
                [kAXPositionAttribute, kAXSizeAttribute] as CFArray, [], &values)
            if error == .invalidUIElement { return (nil, .detached) }
            guard error == .success, let values, let bounds = ComposerPlacement.geometry(from: values as [CFTypeRef])
            else { return (nil, .unavailable) }
            return (nil, bounds == cardWatch.bounds ? .stationary : .moved)
        }
        guard let ring = cachedIndicator else { return (nil, .unavailable) }
        if ring.kind == .modelButton && ProcessInfo.processInfo.systemUptime >= nextModelScanAt {
            return (nil, .revalidate)
        }
        var value: CFTypeRef?
        let readStarted = ProcessInfo.processInfo.systemUptime
        let readCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let error = AXUIElementCopyAttributeValue(ring.element, kAXPositionAttribute as CFString, &value)
        let readEnded = ProcessInfo.processInfo.systemUptime
        if readEnded - readStarted >= 0.016 {
            let cpuMS = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- readCPU) / 1_000_000
            diagnostics.record("Ring probe read: start=\(Int(readStarted * 1000)) end=\(Int(readEnded * 1000)) wall_ms=\((readEnded - readStarted) * 1000) cpu_ms=\(cpuMS) error=\(error.rawValue) has_value=\(value != nil) kind=\(String(describing: ring.kind))")
        }
        if error == .invalidUIElement { return (nil, .detached) }
        guard error == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return (nil, .unavailable) }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point), point.x.isFinite, point.y.isFinite else {
            return (nil, .unavailable)
        }
        let moved = abs(point.x - ring.frame.minX) > 1 || abs(point.y - ring.frame.minY) > 1
        return (RingSample(x: point.x, at: ProcessInfo.processInfo.systemUptime), moved ? .moved : .stationary)
    }
    private var lastAlignedContentBounds: CGRect?
    private var lastAlignedWindow: CGRect?
    private var lastAlignedOverlay: CGRect?
    private var lastAlignedComposer: AXUIElement?

    private let resolveWindow: (pid_t, CGRect) -> CGRect?
    private var screenWindowFrame: CGRect?

    init(resolveWindow: @escaping (pid_t, CGRect) -> CGRect?) {
        self.resolveWindow = resolveWindow
        // The SDK defines this as the default for AX messaging in this process;
        // it does not change the target app or other accessibility clients.
        let error = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), ComposerPlacement.accessibilityReadTimeout)
        log.notice("AX read timeout default: milliseconds=30 result=\(error.rawValue); subscription overrides are scoped")
    }

    var observationElements: [AXUIElement] {
        [cachedWindow, cachedMainPane, cachedMainComposer, cachedEditor?.element,
         cachedDivider, cachedIndicator?.element, alternativeSurface].compactMap { $0 } + blockingInputCache
    }

    var needsRecovery: Bool {
        if passPlacementValidated && cachedIndicator == nil { return false }
        return search != nil || cachedIndicator == nil || cachedEditor == nil ||
            (readPass.interrupted && !passPlacementValidated)
    }
    var canRetryMissingControlsSoon: Bool {
        !readPass.interrupted && cachedWindowFromMain && windowSelection == "main" &&
            !sidebarCoverage.hidden
    }
    var canWatchMissingAnchor: Bool {
        canRetryMissingControlsSoon && passRejection == .anchorMissing && cachedEditor != nil
    }
    var canWatchMissingEditor: Bool {
        validatedMainWindow && canRetryMissingControlsSoon && passRejection == .editorMissing &&
            cachedEditor == nil && !hasSecondaryPane && !observedSidebarHit && openMenus.isEmpty
    }
    var searchInProgress: Bool { search != nil && !sidebarCoverage.hidden }
    var placementRejection: PlacementRejection? { sidebarCoverage.hidden ? .sidebarCovered : passRejection }

    // Called on the lookup queue from already collected data. No AX query.
    func recoveryTraceFields(startedAt: TimeInterval) -> String {
        let anchor = cachedIndicator.map { $0.kind == .nativeRing ? "native-ring" : "model-button" } ?? "none"
        let freshAnchor = cachedIndicator.map { $0.readAt >= startedAt } ?? false
        let reason = placementRejection.map { " reason=\($0.rawValue)" } ?? ""
        var question = questionTrace.map { " question=\($0)" } ?? ""
        if questionMotionDetected { question += " card_motion=true" }
        if questionEditorFound { question += " card_editor_found=true" }
        let clearance = gapTrace.map { trace in
            let probe = trace.menuProbe.map { " menu_probe=\($0)" } ?? ""
            return " gap_points=\(trace.points) gap_hits=\(trace.hits) menu_candidates=\(openMenus.count) menu_bounds=\(menuFrames?.count ?? 0)\(probe)"
        } ?? ""
        return "anchor=\(anchor) fresh_anchor=\(freshAnchor) editor=\(cachedEditor != nil) interrupted=\(readPass.interrupted) sidebar=\(sidebarCoverage.hidden) sidebar_hit=\(observedSidebarHit) searching=\(searchInProgress)\(reason)\(question)\(clearance)"
    }

    // Used by the explicit re-locate action on the lookup queue. Retain the
    // existing sidebar guard and learned routes, but discard stale handles
    // and last-frame hints before reading the current window.
    func invalidateLastPlacement() {
        cardWatch = nil
        cachedWindow = nil
        validatedMainWindow = false
        cachedWindowFromMain = false
        cachedEditor = nil
        cachedIndicator = nil
        cachedMainComposer = nil
        cachedMainPane = nil
        cachedDivider = nil
        blockingInputCache = []
        alternativeSurface = nil
        cachedQuestionControls = nil
        questionPath = nil
        alignment = .init()
        lastWindowFrame = nil
        lastAlignedWindow = nil
        lastAlignedContentBounds = nil
        lastAlignedOverlay = nil
        lastAlignedComposer = nil
        lastEditorFrame = nil
        recoveryStartedAt = nil
        search = nil
    }

    // A fast but inconclusive read during reflow may get one new pass. Share
    // the existing budget across causes and never present the first frame.
    func locateForPresentation(pid: pid_t, sizes: [CGSize], checkKnownWindow: Bool = false,
                               trigger: String = "request", openMenus: [AXUIElement] = [],
                               collectClearance: Bool = false, windowGeometryNotified: Bool = false,
                               onShrink: ((CGRect) -> Void)? = nil) -> Location {
        let start = ProcessInfo.processInfo.systemUptime
        // A moving pair can be verified locally, without starting another
        // window lookup or scanning the document. Never extend recovery.
        let mayRebind = trigger != "recovery" && trigger != "anchor-watch"
        resizeDeadline = mayRebind ? start + 0.016 : nil
        questionRebindDeadline = mayRebind ? start + 0.060 : nil
        // An AX rectangle cannot invalidate a screen-space panel if the
        // previous successful pass required a WindowServer translation.
        if validatedMainWindow, let host = screenWindowFrame, host == lastWindowFrame {
            shrinkHandler = onShrink
        }
        defer { resizeDeadline = nil; shrinkHandler = nil }
        let previousCard = cardWatch
        let previousWindow = lastWindowFrame
        // A layout event may bypass the lightweight probe. Compare only
        // sizes, only for scheduling, after deciding whether to recheck.
        defer {
            if questionHitUnconfirmed, let previousCard, let currentComposer,
               previousCard.bounds.size != currentComposer.bounds.size {
                questionMotionDetected = true
            }
        }
        let result = locate(pid: pid, sizes: sizes, checkKnownWindow: checkKnownWindow,
                            trigger: trigger, openMenus: openMenus, collectClearance: collectClearance, windowGeometryNotified: windowGeometryNotified)
        resizeDeadline = nil
        questionRebindDeadline = nil
        guard !questionMotionDetected, let recheck = presentationRecheck,
              canRetryMissingControlsSoon, !observedSidebarHit, openMenus.isEmpty else { return result }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        // A measured size change invalidates a different sample each time.
        // Only fast first passes may rebind once. An unresolved host without
        // a confirmed resize still uses the original shared throttle.
        let changedDuringRead = recheck == .changedWindow && elapsed < 0.016
        guard changedDuringRead || (start >= nextPresentationCheck && elapsed < 0.030) else { return result }
        switch (recheck, result) {
        case (.ringMoved, .indicatorUnavailable): break
        case (.resizing, .indicatorUnavailable), (.window, .indicatorUnavailable), (.changedWindow, .indicatorUnavailable),
             (.question, .indicatorUnavailable), (.model, .modelVisibilityUnconfirmed),
             (.missingModelHit, .indicatorUnavailable):
            guard validatedMainWindow, trigger != "recovery", trigger != "anchor-watch" else { return result }
        default: return result
        }
        if !changedDuringRead { nextPresentationCheck = start + 0.2 }
        let refreshed = locate(pid: pid, sizes: sizes, trigger: trigger, openMenus: openMenus,
                               collectClearance: collectClearance, windowGeometryNotified: windowGeometryNotified)
        // A failed first pass clears the watch. The old width may only arm
        // bounded tracking, never supply any part of the returned frame.
        if case .aligned = refreshed, let previousCard, let cardWatch, previousWindow == lastWindowFrame {
            composerResizedHorizontally = abs(cardWatch.bounds.width - previousCard.bounds.width) >= 8
        }
        return refreshed
    }

    func locate(pid: pid_t, sizes: [CGSize], checkKnownWindow: Bool = false, trigger: String = "request",
                openMenus: [AXUIElement] = [], collectClearance: Bool = false, windowGeometryNotified: Bool = false) -> Location {
        presentationRecheck = nil
        completedEditorScan = nil
        passRejection = nil
        screenWindowFrame = nil
        gapTrace = collectClearance ? (0, 0, nil) : nil
        observedSidebarHit = false
        self.openMenus = openMenus
        menuFrames = nil
        questionTrace = nil
        questionEditorFound = false
        questionMotionDetected = false
        questionHitUnconfirmed = false
        metadataPass.reset()
        scopePass.reset()
        containerPass.reset()
        currentComposer = nil
        resolvedRoute = nil
        passReads = 0
        passReadMilliseconds = 0
        passCacheHits = 0
        passGeometryBatches = 0
        passGeometryFallbacks = 0
        passRouteHits = 0
        passMetadataBatches = 0
        passMetadataFallbacks = 0
        readPass.reset()
        passPlacementValidated = false
        passPhase = "window"
        passReadContext = "none"
        windowReadSource = "application"
        windowSelection = "none"
        passWindowCalls.removeAll(keepingCapacity: true)
        passWindowReplies.removeAll(keepingCapacity: true)
        passPhaseTimes.removeAll(keepingCapacity: true)
        passMaxCallMilliseconds = 0
        passMaxCallOperation = "none"
        passMaxCallPhase = "none"
        gapBlocks = []
        gapBlockRects = []
        blockingInputs = []
        if lookupPID != pid {
            lookupPID = pid
            cachedWindowFromMain = false
            windowBatchSupported = true
            cachedWindow = nil
            lastWindowFrame = nil
            alignment = .init()
            cachedQuestionControls = nil
            questionPath = nil
            sidebarCoverage.mainIsVisible()
            routes.reset()
            capturedRouteOrigin = nil
            capturedRouteKind = nil
            batchGeometryEnabled = true
            applicationWindowBatchSupported = true
            batchMetadataEnabled = true
            batchNativeIdentityEnabled = true
            batchButtonLabelsEnabled = true
            batchDiscoveryEnabled = true
        }
        windowLookupContext = "trigger=\(trigger) check_known=\(checkKnownWindow) cached_main=\(cachedWindowFromMain) batch_supported=\(windowBatchSupported)"
        if currentSizes != sizes { lastPlacedWidth = nil }
        currentSizes = sizes
        quotaActivity = false
        composerResizedHorizontally = false
        let startedAt = ProcessInfo.processInfo.systemUptime
        passPhaseStarted = startedAt
        defer { recordPass(startedAt: startedAt) }
        let priorWindow = lastWindowFrame
        let previousCard = cardWatch
        cardWatch = nil
        let location = locateCurrent(pid: pid, sizes: sizes, checkKnownWindow: checkKnownWindow, trigger: trigger)
        if case .aligned(let bar) = location, passPlacementValidated {
            // All controls, hit tests and recovery hints are in AX space. The
            // complete AX tree can be internally consistent and still displaced.
            // Resolve only the current successful pass, never a stationary probe.
            guard let window = lastWindowFrame else { return .windowUnavailable }
            let host = resolveWindow(pid, window)
            // A move can change only the origin, including between displays.
            // Compare both dimensions and origin before committing either pass.
            let checkGeometry = windowGeometryNotified || (priorWindow != nil && priorWindow != window)
            let live = checkGeometry && (host != nil || windowGeometryNotified || resizeDeadline != nil)
                ? cachedWindow.flatMap { frame($0) } : window
            guard let host, live == window, !readPass.interrupted else {
                passPlacementValidated = false
                if let live, live.size != window.size, live.origin == window.origin,
                   validatedMainWindow, cachedWindowFromMain, !readPass.interrupted {
                    if live.width < window.width || live.height < window.height {
                        shrinkHandler?(live)
                        // Suppress a duplicate callback, not a further shrink.
                        if let notify = shrinkHandler {
                            shrinkHandler = { if $0 != live { notify($0) } }
                        }
                    }
                    presentationRecheck = .changedWindow
                } else if cachedIndicator?.kind == .nativeRing { presentationRecheck = .window }
                log.notice("Placement window: state=unconfirmed")
                return sidebarCoverage.hidden ? .mainIndicatorUnavailable : .indicatorUnavailable
            }
            // During a display handoff AX and WindowServer may publish
            // different screens in either order. A size match alone cannot
            // tell which one is current. Wait for a fresh, coherent pass.
            guard host.intersects(window) else {
                passPlacementValidated = false
                log.notice("Placement window: state=unconfirmed")
                return sidebarCoverage.hidden ? .mainIndicatorUnavailable : .indicatorUnavailable
            }
            let dx = host.minX - window.minX
            let dy = host.minY - window.minY
            let target = bar.offsetBy(dx: dx, dy: dy)
            guard host.contains(target) else {
                passPlacementValidated = false
                log.notice("Placement window: state=unconfirmed")
                return .indicatorUnavailable
            }
            if dx != 0 || dy != 0 {
                log.notice("Placement window: state=translated dx=\(dx.rounded()) dy=\(dy.rounded())")
            }
            screenWindowFrame = host
            if let previousCard, let cardWatch, priorWindow == window {
                composerResizedHorizontally = abs(cardWatch.bounds.width - previousCard.bounds.width) >= 8
            }
            validatedMainWindow = cachedWindowFromMain
            sidebarCoverage.mainIsVisible()
            return .aligned(target)
        } else if sidebarCoverage.hidden {
            return location.whileSidebarCovered(readInterrupted: readPass.interrupted)
        }
        guard readPass.interrupted, !passPlacementValidated else { return location }
        // A partial read cannot establish the current chat's anchor. In
        // particular, do not project the last chat's ring onto this editor.
        search = nil
        quotaActivity = false
        if recoveryStartedAt == nil { recoveryStartedAt = startedAt }
        noteRejection(.axInterrupted)
        return .indicatorUnavailable
    }

    private func noteRejection(_ rejection: PlacementRejection) {
        passRejection = rejection
        log.notice("Overlay placement reason: \(rejection.rawValue)")
    }

    private func checkMainWindow(_ window: AXUIElement) -> CGRect? {
        windowReadSource = "window-check"
        guard let reply = readBatch(window, names: ComposerPlacement.mainWindowAttributes,
                                    operation: "main-window-state") else { return nil }
        if reply.error == .cannotComplete { cachedWindowFromMain = false }
        if reply.error == .notImplemented || reply.error == .attributeUnsupported { windowBatchSupported = false }
        guard reply.error == .success, let array = reply.value else { return nil }
        let values = array as [CFTypeRef]
        if values.first.map({ CFGetTypeID($0) != CFBooleanGetTypeID() }) == true {
            windowBatchSupported = false
        }
        return ComposerPlacement.confirmedMainWindowFrame(values)
    }

    private func applicationWindowFrame(_ window: AXUIElement) -> CGRect? {
        ComposerPlacement.readApplicationWindowFrame(batch: {
            guard self.applicationWindowBatchSupported else { return .unsupported }
            guard let reply = self.readBatch(window, names: ComposerPlacement.applicationWindowAttributes,
                                            operation: "application-window-state") else { return .unavailable }
            switch reply.error {
            case .success:
                guard let values = reply.value else { return .unavailable }
                return .values(values as [CFTypeRef])
            case .notImplemented, .attributeUnsupported:
                self.applicationWindowBatchSupported = false
                return .unsupported
            default: return .unavailable
            }
        }, minimized: { self.attribute(window, kAXMinimizedAttribute) },
           geometry: { self.frame(window) })
    }

    private func locateCurrent(pid: pid_t, sizes: [CGSize], checkKnownWindow: Bool, trigger: String) -> Location {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var recoverySource = "cache"
        guard !sizes.isEmpty else { return .windowUnavailable }
        let app = AXUIElementCreateApplication(pid)
        // A popup may temporarily own keyboard focus during a chat switch.
        // Its focused window is not the native main chat window.
        let verifiedFrame = checkKnownWindow && cachedWindowFromMain && windowBatchSupported
            ? cachedWindow.flatMap(checkMainWindow) : nil
        guard !readPass.interrupted else { return .windowUnavailable }
        if verifiedFrame != nil { windowReadSource = "verified-window" }
        else if windowReadSource == "window-check" { windowReadSource = "application-fallback" }
        let mainWindow = verifiedFrame != nil ? cachedWindow : element(attribute(app, kAXMainWindowAttribute))
        // Do not label an aborted pass as a focused-window read that never ran.
        guard !readPass.interrupted else { return .windowUnavailable }
        windowSelection = mainWindow != nil ? "main" : "focused"
        guard let window = mainWindow ?? element(attribute(app, kAXFocusedWindowAttribute)) else {
            return .windowUnavailable
        }
        guard let windowFrame = verifiedFrame ?? applicationWindowFrame(window) else { return .windowUnavailable }

        if cachedWindow.map({ CFEqual($0, window) }) != true {
            windowBatchSupported = true
            let sameBounds = lastWindowFrame == windowFrame
            log.notice("Window anchor rebound: retained=\(sameBounds), main=\(mainWindow != nil), width=\(Int(windowFrame.width)), height=\(Int(windowFrame.height))")
            cachedWindow = window
            validatedMainWindow = false
            cachedIndicator = nil
            cachedMainComposer = nil
            cachedEditor = nil
            lastAlignedComposer = nil
            cachedMainPane = nil
            cachedDivider = nil
            blockingInputCache = []
            cachedQuestionControls = nil
            questionPath = nil
            hasSecondaryPane = false
            hasMainEditor = false
            if !sameBounds { alignment = .init(); alternativeSurface = nil }
            search = nil
            recoveryStartedAt = nil
        }
        cachedWindowFromMain = mainWindow != nil
        if validatedMainWindow, cachedWindowFromMain, let previous = lastWindowFrame,
           previous.origin == windowFrame.origin,
           windowFrame.width < previous.width || windowFrame.height < previous.height {
            shrinkHandler?(windowFrame)
        }
        lastWindowFrame = windowFrame
        beginPhase("anchors")
        passReadContext = "anchor-rebind"
        if let editor = cachedEditor, let ring = cachedIndicator {
            // An ownership walk can span several animation frames. Read the
            // two positions together, after checking both live identities.
            let validEditor = editor.pane != .secondary &&
                withReadContext("cached-editor-role", { attribute(editor.element, kAXRoleAttribute) }) as? String == kAXTextAreaRole &&
                withReadContext("cached-editor-owner", { belongsToMainWindow(editor.element) })
            let label = withReadContext("cached-anchor-label", { cachedAnchorLabel(ring.element, kind: ring.kind) })
            let validRing = label != nil && withReadContext("cached-anchor-owner", { belongsToMainWindow(ring.element) })
            let editorFrame = validEditor ? bounds(of: editor.element, in: windowFrame) : nil
            let ringFrame = validRing ? bounds(of: ring.element, in: windowFrame) : nil
            // A busy renderer has not said either handle is detached. Keep
            // both as hints and revalidate on the existing recovery schedule.
            guard !readPass.interrupted else { return .indicatorUnavailable }
            cachedEditor = editorFrame.map { Editor(element: editor.element, frame: $0, pane: editor.pane) }
            if let ringFrame, let label {
                cachedIndicator = Indicator(element: ring.element, frame: ringFrame, pane: ring.pane, label: label,
                    readAt: ProcessInfo.processInfo.systemUptime, kind: ring.kind)
            } else {
                cachedIndicator = nil
                log.notice("Discarded stale context indicator")
            }
        } else if let editor = cachedEditor {
            let refreshed = withReadContext("editor-only-rebind", {
                makeEditor(editor.element, pane: editor.pane, windowFrame: windowFrame)
            })
            guard !readPass.interrupted else { return .indicatorUnavailable }
            cachedEditor = refreshed
        } else if let ring = cachedIndicator {
            let refreshed = ring.kind == .nativeRing ? contextIndicator(ring.element,
                role: attribute(ring.element, kAXRoleAttribute) as? String, pane: ring.pane, windowFrame: windowFrame) : nil
            guard !readPass.interrupted else { return .indicatorUnavailable }
            cachedIndicator = refreshed
        }
        if cachedEditor == nil {
            var focused = element(withReadContext("focused-element", { attribute(app, kAXFocusedUIElementAttribute) }))
            for _ in 0..<8 {
                guard let node = focused else { break }
                if let editor = withReadContext("focused-editor-candidate", { makeEditor(node, pane: .unmarked, windowFrame: windowFrame) }) {
                    cachedEditor = editor
                    break
                }
                focused = element(withReadContext("focused-parent", { attribute(node, kAXParentAttribute) }))
            }
        }
        if let indicator = cachedIndicator, let editor = cachedEditor,
           !ComposerPlacement.matchesComposer(indicator: indicator.frame, editor: editor.frame) {
            cachedEditor = nil
        }
        if cachedEditor == nil, cachedIndicator == nil, mainWindow != nil, validatedMainWindow,
           attachmentMode == "question-card-without-footer", !readPass.interrupted {
            beginPhase("question-editor")
            cachedEditor = recoverQuestionEditor(in: window, windowFrame: windowFrame)
            questionEditorFound = cachedEditor != nil
        }
        if cachedIndicator == nil || cachedIndicator?.kind == .modelButton {
            recoverFooter(in: windowFrame)
        }
        // During tracking the known card can be revalidated locally. Give
        // a restored native footer first refusal, and fall back to discovery
        // if any of the live controls have changed identity or ownership.
        if cachedIndicator == nil, mainWindow != nil, validatedMainWindow,
           let editor = cachedEditor, let controls = cachedQuestionControls,
           ["position-watch", "probe32", "reflow-watch", "ax", "recovery"].contains(trigger) {
            beginPhase("question-card")
            let sampledAt = ProcessInfo.processInfo.systemUptime
            if let question = validateQuestionCard(controls, editor: editor, window: windowFrame) {
                return placeQuestion(question, editor: editor, window: window, windowFrame: windowFrame,
                    app: app, pid: pid, sizes: sizes, startedAt: startedAt, sampledAt: sampledAt,
                    known: true, mayRecheck: trigger != "recovery")
            }
        }
        if cachedEditor == nil || cachedIndicator == nil {
            if recoveryStartedAt == nil { recoveryStartedAt = startedAt }
            // Chat changes replace the old container together with its footer.
            // Rebind from the new editor before trying the stale container or
            // searching an entire transcript.
            var focusedComposer: AXUIElement?
            if let editor = cachedEditor,
               let expected = cachedIndicator?.frame ?? alignment.indicatorFrame(in: windowFrame, composer: editor.frame),
               let composer = withReadContext("composer-parent-chain", { composerContainer(for: editor, indicator: expected) }) {
                focusedComposer = composer
            }
            beginPhase("routes")
            let recovery = recoverRoutes(in: window, windowFrame: windowFrame)
            if let editor = recovery.editor, let indicator = recovery.indicator {
                cachedMainComposer = recovery.composer
                cachedEditor = editor
                cachedIndicator = indicator
                search = nil
                recoverySource = recovery.source ?? "layout-route"
            } else if let composer = focusedComposer ?? recovery.composer ?? cachedMainComposer {
                cachedMainComposer = composer
                beginPhase("local-search")
                var budget = ComposerPlacement.FooterSearchBudget()
                let controls = findControlsInComposer(composer, windowFrame: windowFrame, budget: &budget)
                if let editor = controls.editor { cachedEditor = editor }
                if let indicator = controls.indicator {
                    cachedIndicator = indicator
                    search = nil
                    recoverySource = "input-container"
                }
            }
        }
        if cachedEditor == nil, mainWindow != nil,
           let editor = rediscoverEditor(app: app, windowFrame: windowFrame) {
            cachedEditor = editor
            if cachedIndicator == nil { recoverFooter(in: windowFrame) }
            if cachedIndicator != nil { recoverySource = "editor-hit" }
        }
        if cachedIndicator == nil, let editor = cachedEditor,
           let previous = alignment.indicatorFrame(in: windowFrame, composer: editor.frame) {
            beginPhase("hit-recovery")
            if let hit = hitTest(AXUIElementCreateSystemWide(), at: CGPoint(x: previous.midX, y: previous.midY)) {
                var current: AXUIElement? = hit
                for _ in 0..<4 {
                    guard let node = current else { break }
                    if let indicator = contextIndicator(node, role: attribute(node, kAXRoleAttribute) as? String,
                                                        pane: .main, windowFrame: windowFrame) {
                        cachedIndicator = indicator
                        search = nil
                        recoverySource = "previous-position"
                        break
                    }
                    current = element(attribute(node, kAXParentAttribute))
                }
            }
        }
        if cachedIndicator == nil || cachedEditor == nil {
            beginPhase("search")
            let result = findMainIndicator(in: window, windowFrame: windowFrame)
            hasSecondaryPane = result.hasSecondaryPane
            if let indicator = result.indicator {
                cachedIndicator = indicator
                recoverySource = "primary-pair"
            }
        }

        if cachedIndicator == nil, cachedEditor != nil {
            recoverFooter(in: windowFrame)
        }
        guard !readPass.interrupted else { return .indicatorUnavailable }
        guard let anchor = cachedIndicator, let editor = cachedEditor else {
            if mainWindow != nil, let editor = cachedEditor {
                beginPhase("question-card")
                let sampledAt = ProcessInfo.processInfo.systemUptime
                let revalidated = cachedQuestionControls.flatMap {
                    validateQuestionCard($0, editor: editor, window: windowFrame)
                }
                let question = revalidated ?? questionCard(around: editor, in: windowFrame)
                if let question {
                    return placeQuestion(question, editor: editor, window: window, windowFrame: windowFrame,
                        app: app, pid: pid, sizes: sizes, startedAt: startedAt, sampledAt: sampledAt,
                        known: revalidated != nil, mayRecheck: trigger != "recovery" && trigger != "anchor-watch")
                } else {
                    if questionTrace == nil { questionTrace = "controls-missing" }
                    if !readPass.interrupted { cachedQuestionControls = nil }
                }
            }
            noteRejection(cachedEditor == nil ? .editorMissing : .anchorMissing)
            return hasSecondaryPane ? .mainIndicatorUnavailable : .indicatorUnavailable
        }
        cachedQuestionControls = nil
        questionPath = nil
        return placePair(anchor, editor, window: window, windowFrame: windowFrame,
                         app: app, pid: pid, sizes: sizes, recoverySource: recoverySource)
    }

    private func placeQuestion(_ question: Question, editor: Editor, window: AXUIElement, windowFrame: CGRect,
                               app: AXUIElement, pid: pid_t, sizes: [CGSize], startedAt: TimeInterval,
                               sampledAt: TimeInterval, known: Bool, mayRecheck: Bool) -> Location {
        questionHitUnconfirmed = false
        currentComposer = question.snapshot
        var retriedAncestor = false
        var usedSystemHit = false
        var applicationHit: ComposerPlacement.ModelHit = .unavailable
        let visibility = ComposerPlacement.questionVisibility(in: question.actionFrame, application: {
            applicationHit = self.questionHit(app, point: $0, card: question.snapshot)
            return applicationHit
        }, system: {
            guard !self.readPass.interrupted,
                  !retriedAncestor || ProcessInfo.processInfo.systemUptime - startedAt < 0.060
            else { return .unavailable }
            usedSystemHit = true
            return self.questionHit(AXUIElementCreateSystemWide(), point: $0, card: question.snapshot)
        }, retryAncestor: {
            retriedAncestor = known && mayRecheck && self.validatedMainWindow && self.canRetryMissingControlsSoon &&
                !self.observedSidebarHit && self.openMenus.isEmpty &&
                ProcessInfo.processInfo.systemUptime - startedAt < 0.060
            return retriedAncestor
        }, stillCurrent: {
            guard let current = self.validateQuestionCard(question.controls, editor: editor, window: windowFrame)
            else { return false }
            return current.actionFrame == question.actionFrame && current.skipFrame == question.skipFrame &&
                current.snapshot.bounds == question.snapshot.bounds &&
                self.frame(editor.element) == editor.frame
        })
        // Only a measured change can invalidate a concrete obstruction.
        // Rebind once inside this window, without another transcript search,
        // and never chain a local retry into a second presentation pass.
        func recheck(requiresMovement: Bool, geometryChanged: Bool = false) -> Location {
            let now = ProcessInfo.processInfo.systemUptime
            guard known, validatedMainWindow, canRetryMissingControlsSoon,
                  !observedSidebarHit, openMenus.isEmpty, passRejection != .menuCovered else { return .indicatorUnavailable }
            questionHitUnconfirmed = true
            guard mayRecheck, let deadline = questionRebindDeadline, now < deadline else { return .indicatorUnavailable }
            let moved = geometryChanged || frame(question.controls.submit).map {
                $0 != question.actionFrame && windowFrame.contains($0)
            } == true
            guard moved else {
                if !requiresMovement && !readPass.interrupted && startedAt >= nextPresentationCheck &&
                    now - startedAt < 0.030 { presentationRecheck = .question }
                return .indicatorUnavailable
            }
            metadataPass.reset()
            scopePass.reset()
            containerPass.reset()
            let resampledAt = ProcessInfo.processInfo.systemUptime
            guard resampledAt < deadline, frame(window) == windowFrame,
                  let fresh = makeEditor(editor.element, pane: editor.pane, windowFrame: windowFrame),
                  let live = validateQuestionCard(question.controls, editor: fresh, window: windowFrame),
                  !readPass.interrupted, ProcessInfo.processInfo.systemUptime < deadline,
                  live.snapshot.bounds != question.snapshot.bounds || live.actionFrame != question.actionFrame ||
                    live.skipFrame != question.skipFrame || fresh.frame != editor.frame else { return .indicatorUnavailable }
            questionMotionDetected = true
            cachedEditor = fresh
            passRejection = nil
            gapBlocks.removeAll(keepingCapacity: true)
            return placeQuestion(live, editor: fresh, window: window, windowFrame: windowFrame,
                app: app, pid: pid, sizes: sizes, startedAt: startedAt, sampledAt: resampledAt,
                known: true, mayRecheck: false)
        }
        switch visibility {
        case .visible: break
        case .sidebar:
            questionTrace = "sidebar"
            noteCovered("sidebar-at-question-card")
            return .mainIndicatorUnavailable
        case .unavailable:
            questionTrace = "hit-missing"
            return recheck(requiresMovement: false)
        case .broadMainGroup, .obstructed:
            questionTrace = visibility == .broadMainGroup ? "hit-ancestor" : "hit-mismatch"
            return recheck(requiresMovement: visibility != .broadMainGroup || applicationHit != .broadMainGroup)
        }
        questionTrace = "clearance"
        blockingInputs = [editor.element]
        gapBlockRects = [editor.frame]
        if let alternative = alternativePlacement(app: app, pid: pid, windowFrame: windowFrame,
            editor: editor, sizes: sizes, allowRetainedPosition: false), !readPass.interrupted {
            // Learn the short editor path first, once on discovery. Only
            // commit it after the final live geometry check succeeds.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.012
            let discoveredPath = known ? nil : QuestionPath(
                editor: path(to: editor.element, from: question.controls.card, deadline: deadline),
                card: path(to: question.controls.card, from: window, deadline: deadline))
            guard frame(question.controls.card) == question.snapshot.bounds,
                  frame(question.controls.skip) == question.skipFrame,
                  frame(question.controls.submit) == question.actionFrame,
                  frame(editor.element) == editor.frame, !readPass.interrupted else {
                noteRejection(.pairMismatch)
                if !known { presentationRecheck = .question }
                return recheck(requiresMovement: true, geometryChanged: true)
            }
            cardWatch = (question.snapshot.bounds, sampledAt)
            passPlacementValidated = true
            questionTrace = usedSystemHit ? "confirmed-system" :
                (known ? "confirmed-live" : "confirmed-discovered")
            if let discoveredPath { questionPath = discoveredPath }
            cachedQuestionControls = question.controls
            alternativeSurface = alternative.surface
            blockingInputCache = blockingInputs
            lastPlacedWidth = alternative.frame.width
            search = nil
            recoveryStartedAt = nil
            if attachmentMode != "question-card-without-footer" {
                attachmentMode = "question-card-without-footer"
                log.notice("Overlay attachment: question-card-without-footer")
            }
            return .aligned(alternative.frame)
        }
        if !sidebarCoverage.hidden && passRejection != .menuCovered && !readPass.interrupted {
            noteRejection(.anchorMissing)
        }
        return hasSecondaryPane ? .mainIndicatorUnavailable : .indicatorUnavailable
    }

    private func placePair(_ anchor: Indicator, _ editor: Editor, window: AXUIElement, windowFrame: CGRect,
                           app: AXUIElement, pid: pid_t, sizes: [CGSize], recoverySource: String) -> Location {
        let indicatorFrame = anchor.frame
        guard ComposerPlacement.matchesComposer(indicator: indicatorFrame, editor: editor.frame) else {
            log.notice(ComposerPlacement.driftDiagnostic("pair-mismatch", editor: editor.frame, anchor: indicatorFrame))
            noteRejection(.pairMismatch)
            cachedIndicator = nil
            cachedEditor = nil
            return .mainIndicatorUnavailable
        }
        let isModelAnchor = anchor.kind == .modelButton
        if isModelAnchor {
            // A hidden main footer can remain in AX when the side chat covers it.
            switch modelHit(app: app, anchor: anchor, editor: editor, window: windowFrame) {
            case .visible: break
            case .sidebar:
                noteCovered("sidebar-at-model")
                return .mainIndicatorUnavailable
            case .unavailable:
                if !readPass.interrupted { noteRejection(.modelHitUnavailable) }
                return .indicatorUnavailable
            case .obstructed:
                if !readPass.interrupted { noteRejection(.modelHitMismatch) }
                return .obstructed
            case .broadMainGroup:
                noteRejection(.modelHitUnconfirmed)
                return .modelVisibilityUnconfirmed
            }
        }
        if !isModelAnchor {
            let label = anchor.label
            quotaActivity = quotaActivity || (lastContextLabel.map { $0 != label } ?? false)
            lastContextLabel = label
        }
        beginPhase("clearance")
        ringBlockedGap = false
        gapBlocks = []
        gapBlockRects = []
        blockingInputs = []
        currentComposer = composerSnapshot(for: editor, indicator: indicatorFrame)
        let contentBounds = currentComposer?.bounds ?? editor.frame
        let normalFrames = ComposerPlacement.normalSizes(sizes, composer: contentBounds,
            indicator: indicatorFrame, previousWidth: lastPlacedWidth).compactMap {
            ComposerPlacement.frame(window: windowFrame, indicator: indicatorFrame, size: $0)
        }
        // A transient hit-test miss is not evidence that a known answer field
        // disappeared. Revalidate its actual bounds and observe its lifecycle.
        for input in blockingInputCache {
            if let bounds = blockingInputFrame(input, overlapping: normalFrames) {
                blockingInputs.append(input)
                gapBlockRects.append(bounds)
            }
        }
        if blockingInputs.isEmpty,
           let card = currentComposer?.bounds, card.height - editor.frame.height > 96,
           let input = inputOverlapping(normalFrames, in: window) {
            blockingInputs.append(input)
            if let bounds = frame(input) { gapBlockRects.append(bounds) }
        }
        var proposed = normalFrames.first {
            ComposerPlacement.avoidsInputs($0, inputs: gapBlockRects) &&
                (!isModelAnchor || contentBounds.contains($0)) &&
                gapIsClear(app: app, pid: pid, frame: $0, checking: isModelAnchor ? .content : .toolbar)
        }
        if passRejection == .menuCovered { return .obstructed }
        var alternative: (frame: CGRect, surface: AXUIElement, bounds: CGRect)?
        if proposed == nil, !blockingInputs.isEmpty {
            alternative = alternativePlacement(app: app, pid: pid, windowFrame: windowFrame,
                editor: editor, sizes: sizes)
            proposed = alternative?.frame
        }
        guard !readPass.interrupted else { return .indicatorUnavailable }
        if passRejection == .menuCovered { return .obstructed }
        // During a shrink, the native ring itself can move over the slot
        // being tested. Other controls, menus and sidebars remain blockers.
        if proposed == nil, ringBlockedGap, let result = recheckResize() { return result }
        guard let proposed else {
            if isModelAnchor { fallbackReport("clearance", "reason=no-free-space blocks=\(gapBlocks.joined(separator: ";"))") }
            let summary = gapBlocks.joined(separator: "; ")
            if summary != lastGapSummary {
                lastGapSummary = summary
                log.notice("Overlay gap rejected: \(summary)")
            }
            // The previous slot can identify a covering menu or sidebar. Even
            // when clear, it is not an alternative to the live anchor's slot.
            if !isModelAnchor, (blockingInputs.isEmpty || alternativeSurface != nil),
               !alignment.obstructionIsPersistent(at: ProcessInfo.processInfo.systemUptime,
                    grace: alternativeSurface == nil ? 0.4 : 2),
               let previous = lastAlignedOverlay, lastAlignedWindow == windowFrame,
               ComposerPlacement.avoidsInputs(previous, inputs: gapBlockRects) {
                if alternativeSurface == nil,
                   abs(previous.maxX + 8 - indicatorFrame.minX) > 1 || abs(previous.midY - indicatorFrame.midY) > 1 {
                    log.notice(ComposerPlacement.driftDiagnostic("retained-mismatch", editor: editor.frame,
                        anchor: indicatorFrame, bar: previous))
                }
                _ = gapIsClear(app: app, pid: pid, frame: previous, checking: .retained)
            }
            if !readPass.interrupted, !sidebarCoverage.hidden, passRejection != .menuCovered { noteRejection(.noFreeGap) }
            return .obstructed
        }
        // A reflow during clearance invalidates all hit points. Check the live
        // anchor at the end of a full lookup, never in the periodic position probe.
        // AX can publish the resized editor before updating either footer
        // control. A stationary ring alone does not validate the original row.
        let liveEditor = frame(editor.element)
        let liveAnchor = readPass.interrupted ? nil : frame(anchor.element)
        guard !readPass.interrupted else { return .indicatorUnavailable }
        func recheckResize() -> Location? {
            guard let deadline = resizeDeadline, ProcessInfo.processInfo.systemUptime < deadline,
                  validatedMainWindow, canRetryMissingControlsSoon, !observedSidebarHit, openMenus.isEmpty,
                  !isModelAnchor, attachmentMode == "native-ring", blockingInputs.isEmpty,
                  alternative == nil, let container = currentComposer?.element else { return nil }
            resizeDeadline = nil
            // Do not carry ownership, geometry or hit-test answers across the reflow.
            metadataPass.reset()
            scopePass.reset()
            containerPass.reset()
            guard let freshEditor = makeEditor(editor.element, pane: editor.pane, windowFrame: windowFrame),
                  freshEditor.frame != editor.frame,
                  let freshRing = contextIndicator(anchor.element, role: attribute(anchor.element, kAXRoleAttribute) as? String,
                                                   pane: anchor.pane, windowFrame: windowFrame),
                  freshRing.frame != indicatorFrame,
                  ComposerPlacement.matchesComposer(indicator: freshRing.frame, editor: freshEditor.frame),
                  isDescendant(freshEditor.element, of: container), isDescendant(freshRing.element, of: container),
                  !readPass.interrupted, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            cachedEditor = freshEditor
            cachedIndicator = freshRing
            return placePair(freshRing, freshEditor, window: window, windowFrame: windowFrame,
                             app: app, pid: pid, sizes: sizes, recoverySource: recoverySource)
        }
        guard liveEditor == editor.frame, liveAnchor == indicatorFrame else {
            let missing = liveEditor == nil || liveAnchor == nil
            if !missing, liveEditor != editor.frame, liveAnchor != indicatorFrame,
               let result = recheckResize() { return result }
            let reason: String
            if missing { reason = "recheck-missing" }
            else if liveAnchor == indicatorFrame { reason = "editor-moved" }
            else { reason = isModelAnchor ? "model-moved" : "ring-moved" }
            log.notice(ComposerPlacement.driftDiagnostic(reason, editor: liveEditor ?? editor.frame,
                anchor: indicatorFrame, live: liveAnchor, bar: proposed))
            noteRejection(missing ? .anchorMissing : .pairMismatch)
            if !missing && !isModelAnchor && liveAnchor != indicatorFrame {
                presentationRecheck = liveEditor == editor.frame ? .ringMoved : .resizing
            }
            // The next pass rechecks role, ownership and both frames before
            // use. Losing both handles here could force an unbounded tree scan.
            if missing || isModelAnchor || liveAnchor == indicatorFrame || liveEditor == editor.frame {
                cachedIndicator = nil
                if liveEditor != editor.frame { cachedEditor = nil }
            }
            search = nil
            return .indicatorUnavailable
        }
        passPlacementValidated = true
        if let previous = lastAlignedContentBounds, let current = currentComposer?.bounds,
           lastAlignedWindow == windowFrame, attachmentMode == "native-ring", alternative == nil,
           preferredRouteKind == .normal, current.height - editor.frame.height <= 96 {
            composerResizedHorizontally = abs(current.width - previous.width) >= 8
        }
        alternativeSurface = alternative?.surface
        lastAlignedContentBounds = contentBounds
        lastAlignedWindow = windowFrame
        lastAlignedOverlay = proposed
        lastAlignedComposer = currentComposer?.element
        lastPlacedWidth = proposed.width
        blockingInputCache = alternative == nil ? [] : blockingInputs.reduce(into: []) { result, input in
            if !result.contains(where: { CFEqual($0, input) }) { result.append(input) }
        }
        alignment.record(in: windowFrame, indicator: indicatorFrame, size: proposed.size, composer: editor.frame,
                         overlay: alternative?.frame, surface: alternative?.bounds)
        let mode = alternative == nil ? (isModelAnchor ? "model-button" : "native-ring") : "question-card"
        if attachmentMode != mode {
            // A native ring may reappear underneath the fallback without
            // moving the model button. Use the first scheduled position watch
            // for a full check, then keep the normal model scan interval.
            if mode == "model-button" { nextModelScanAt = 0 }
            attachmentMode = mode
            log.notice("Overlay attachment: \(mode), frame=\(String(describing: proposed))")
            if let alternative {
                let blockers = String(describing: gapBlockRects)
                log.notice("Question card placement: card=\(String(describing: alternative.bounds)), avoided=\(blockers)")
            }
        }
        if let recoveryStartedAt {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - recoveryStartedAt) * 1000)
            log.notice("Composer recovery completed: elapsed_ms=\(elapsed), source=\(recoverySource)")
            self.recoveryStartedAt = nil
        }
        if lastEditorFrame != editor.frame {
            lastEditorFrame = editor.frame
            diagnostics.record("Main input anchor: right=\(Double(editor.frame.maxX)), bottom=\(Double(editor.frame.maxY)), ring=\(Double(indicatorFrame.minX))")
            let containerFrame = currentComposer?.bounds
            diagnostics.record("Input geometry: editor=\(String(describing: editor.frame)), ring=\(String(describing: indicatorFrame)), container=\(String(describing: containerFrame))")
        }
        // Cache the smallest input container that also owns its footer.
        if let composer = currentComposer, let indicator = cachedIndicator, indicator.kind == .nativeRing {
            cachedMainComposer = composer.element
            let kind: ComposerPlacement.LayoutKind = alternative != nil || !blockingInputs.isEmpty ||
                composer.bounds.height - editor.frame.height > 96 ? .question : .normal
            beginPhase("cache-path")
            rememberRoute(window: window, composer: composer, editor: editor, indicator: indicator, kind: kind)
        }
        return .aligned(proposed)
    }

    private func retainedFrame(in window: CGRect, size: CGSize, composer: CGRect? = nil) -> CGRect? {
        let content = currentComposer?.bounds ?? cachedMainComposer.flatMap { frame($0) }
        let surface = alternativeSurface.flatMap { element in
            currentComposer.flatMap { CFEqual($0.element, element) ? $0.bounds : nil } ?? frame(element)
        }
        return alignment.retainedFrame(in: window, size: size, composer: composer,
            surface: surface,
            contentBounds: content, fittingSizes: currentSizes)
    }

    private func blockingInputFrame(_ input: AXUIElement, overlapping candidates: [CGRect]) -> CGRect? {
        guard let role = attribute(input, kAXRoleAttribute) as? String,
              role == kAXTextAreaRole || role == kAXTextFieldRole,
              let bounds = frame(input), candidates.contains(where: { $0.intersects(bounds) }),
              belongsToMainWindow(input) else { return nil }
        return bounds
    }

    // Expanded composers can contain a request form rendered in a sibling
    // portal. Discover positive input evidence in the footer band directly,
    // without depending on hit testing or scanning the transcript.
    private func inputOverlapping(_ candidates: [CGRect], in window: AXUIElement) -> AXUIElement? {
        guard let first = candidates.first else { return nil }
        let region = candidates.dropFirst().reduce(first) { $0.union($1) }
        var pending = [window]
        let deadline = ProcessInfo.processInfo.systemUptime + 0.1
        for _ in 0..<400 {
            guard let node = pending.popLast(), ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            if paneOf(node) == .secondary { continue }
            if let bounds = frame(node), !bounds.intersects(region) { continue }
            if blockingInputFrame(node, overlapping: candidates) != nil { return node }
            if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children)
            }
        }
        return nil
    }

    // A compact layout may replace the unfocused editor or the whole card.
    // Look inside the live main card before walking an unrelated transcript.
    // A route alone never establishes an editor, an action or visibility.
    private func recoverQuestionEditor(in window: AXUIElement, windowFrame: CGRect) -> Editor? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.016
        func allowed(_ node: AXUIElement) -> Bool {
            !readPass.interrupted && ProcessInfo.processInfo.systemUptime < deadline &&
                paneOf(node) != .secondary && attribute(node, "AXHidden") as? Bool != true
        }
        func resolve(_ path: ComposerPlacement.TreePath?, from root: AXUIElement) -> AXUIElement? {
            path?.resolve(from: root, children: {
                self.attribute($0, kAXChildrenAttribute) as? [AXUIElement] ?? []
            }, isAllowed: allowed)
        }
        let root = alternativeSurface.flatMap { belongsToMainWindow($0) ? $0 : nil }
            ?? resolve(questionPath?.card, from: window)
        guard let card = root, allowed(card), belongsToMainWindow(card),
              attribute(card, kAXRoleAttribute) as? String != kAXWindowRole,
              let bounds = frame(card), windowFrame.contains(bounds), bounds.height <= 420 else { return nil }
        func fits(_ editor: Editor) -> Bool {
            bounds.contains(editor.frame) && bounds.height > editor.frame.height + 24 &&
                isDescendant(editor.element, of: card) && !readPass.interrupted
        }
        if let node = resolve(questionPath?.editor, from: card),
           let editor = makeEditor(node, pane: .unmarked, windowFrame: windowFrame), fits(editor) {
            return editor
        }
        var budget = ComposerPlacement.FooterSearchBudget(remaining: 48, deadline: deadline)
        let controls = findControlsInComposer(card, windowFrame: windowFrame, budget: &budget)
        guard controls.complete, let editor = controls.editor, fits(editor) else { return nil }
        return editor
    }

    // Recognize the current request form from its two adjacent fixed actions.
    // Restrict discovery to small ancestors of the live editor and their
    // footer bands. Do not inspect question or answer text.
    private func questionCard(around editor: Editor, in window: CGRect)
        -> Question? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.06
        var ancestor = element(attribute(editor.element, kAXParentAttribute))
        var visited = Set<ElementKey>()
        var dismiss: [(AXUIElement, CGRect)] = []
        var submit: [(AXUIElement, CGRect)] = []
        var answerFields: [(AXUIElement, CGRect)] = []
        var inspectedFooter = false
        var missing = "container-missing"
        defer {
            if readPass.interrupted || visited.count >= 64 || ProcessInfo.processInfo.systemUptime >= deadline {
                questionTrace = "scan-limited"
            } else if !inspectedFooter { questionTrace = missing }
            else if dismiss.isEmpty && submit.isEmpty { questionTrace = "footer-empty" }
            else if dismiss.isEmpty || submit.isEmpty { questionTrace = "footer-partial" }
            else { questionTrace = "actions-unverified" }
        }
        // A text area can be wrapped in multiple editor-sized AX groups.
        // Keep the same time and node limits, and never scan a window-sized
        // document or a different pane as a substitute for the card.
        for depth in 0..<10 {
            guard !readPass.interrupted, ProcessInfo.processInfo.systemUptime < deadline,
                  let card = ancestor, attribute(card, kAXRoleAttribute) as? String != kAXWindowRole,
                  paneOf(card) != .secondary else { break }
            ancestor = element(attribute(card, kAXParentAttribute))
            if depth == 9 && ancestor != nil { missing = "container-depth" }
            guard let bounds = frame(card), window.contains(bounds), bounds.contains(editor.frame) else {
                if missing == "container-missing" { missing = "container-bounds" }
                continue
            }
            guard bounds.height > editor.frame.height + 24, bounds.height <= 420 else {
                if missing == "container-missing" { missing = "container-height" }
                continue
            }
            inspectedFooter = true
            // A compact chat editor may sit below a separate answer row.
            // Keep discovery within the same 80 pt footer. Actions above
            // the chat editor require their own verified sibling text area.
            let footer = CGRect(x: bounds.minX, y: max(bounds.minY, bounds.maxY - 80),
                                width: bounds.width, height: min(80, bounds.height))
            var nodes = attribute(card, kAXChildrenAttribute) as? [AXUIElement] ?? []
            while let node = nodes.popLast(), visited.count < 64 {
                guard !readPass.interrupted, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                if CFEqual(node, editor.element) || paneOf(node) == .secondary ||
                    attribute(node, "AXHidden") as? Bool == true { continue }
                guard let nodeFrame = frame(node), footer.intersects(nodeFrame) else { continue }
                if !visited.insert(ElementKey(element: node)).inserted { continue }
                guard let role = attribute(node, kAXRoleAttribute) as? String else { continue }
                if role == kAXButtonRole, bounds.contains(nodeFrame) {
                    switch questionAction(node) {
                    case .skip: dismiss.append((node, nodeFrame))
                    case .submit: submit.append((node, nodeFrame))
                    case nil: break
                    }
                } else if role == kAXTextAreaRole && bounds.contains(nodeFrame) {
                    answerFields.append((node, nodeFrame))
                } else if role == kAXGroupRole || role == "AXRadioGroup" {
                    nodes.append(contentsOf: attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [])
                }
            }
            for (submitButton, submitFrame) in submit {
                if let (skipButton, _) = dismiss.first(where: { questionActionsShareRow($0.1, submitFrame) }),
                   let result = validateQuestionCard(QuestionControls(card: card, skip: skipButton, submit: submitButton,
                       answer: answerFields.first { abs($0.1.midY - submitFrame.midY) <= 8 }?.0),
                       editor: editor, window: window) {
                    return result
                }
            }
        }
        return nil
    }

    private func questionAction(_ button: AXUIElement) -> QuestionAction? {
        guard attribute(button, kAXRoleAttribute) as? String == kAXButtonRole else { return nil }
        for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
            switch attribute(button, key) as? String {
            case "Skip", "Dismiss", "跳过", "略過", "忽略": return .skip
            case "Send", "Send update", "Submit", "Continue", "Next",
                 "发送", "傳送", "提交", "繼續", "继续", "下一步", "下一题", "下一題": return .submit
            default: break
            }
        }
        return nil
    }

    private func questionActionsShareRow(_ skip: CGRect, _ submit: CGRect) -> Bool {
        let gap = submit.minX - skip.maxX
        return gap >= 0 && gap <= 32 && abs(submit.midY - skip.midY) <= 8
    }

    private func questionHit(_ searchRoot: AXUIElement, point: CGPoint, card: ComposerSnapshot)
        -> ComposerPlacement.ModelHit {
        guard let hit = hitTest(searchRoot, at: point), !readPass.interrupted else { return .unavailable }
        if isInSidebar(hit) { return .sidebar }
        guard belongsToMainWindow(hit) else { return .obstructed }
        if isDescendant(hit, of: card.element) {
            return readPass.interrupted ? .unavailable : .visible
        }
        // Only an actual ancestor may receive a narrower follow-up probe.
        // A nearby group, another window or interactive obstruction cannot.
        let role = attribute(hit, kAXRoleAttribute) as? String
        if [kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, "AXWebArea"].contains(role ?? ""),
           isDescendant(card.element, of: hit), frame(hit).map({ $0.contains(card.bounds) }) == true,
           !readPass.interrupted {
            return .broadMainGroup
        }
        return .obstructed
    }

    // Recheck AX identities and fresh bounds, including during periodic
    // lookups. A cached handle is a search hint, not a previous position.
    private func validateQuestionCard(_ controls: QuestionControls, editor: Editor, window: CGRect)
        -> Question? {
        guard !readPass.interrupted, belongsToMainWindow(controls.card),
              isDescendant(editor.element, of: controls.card), isDescendant(controls.skip, of: controls.card),
              isDescendant(controls.submit, of: controls.card), belongsToMainWindow(controls.skip),
              belongsToMainWindow(controls.submit), questionAction(controls.skip) == .skip,
              questionAction(controls.submit) == .submit,
              let card = frame(controls.card), window.contains(card), card.contains(editor.frame),
              let skip = frame(controls.skip), let submit = frame(controls.submit),
              card.contains(skip), card.contains(submit), questionActionsShareRow(skip, submit),
              !readPass.interrupted else { return nil }
        if min(skip.maxY, submit.maxY) <= editor.frame.minY {
            guard let field = controls.answer, !CFEqual(field, editor.element),
                  let answer = makeEditor(field, pane: .unmarked, windowFrame: window),
                  card.contains(answer.frame), answer.frame.maxX <= skip.minX,
                  abs(answer.frame.midY - submit.midY) <= 8,
                  let row = element(attribute(field, kAXParentAttribute)),
                  let left = element(attribute(controls.skip, kAXParentAttribute)),
                  let right = element(attribute(controls.submit, kAXParentAttribute)),
                  CFEqual(row, left), CFEqual(row, right), !CFEqual(row, controls.card),
                  let bounds = frame(row), card.contains(bounds), bounds.maxY <= editor.frame.minY,
                  editor.frame.minY - bounds.maxY <= 24, !readPass.interrupted else { return nil }
        }
        return (ComposerSnapshot(element: controls.card, bounds: card), submit, skip, controls)
    }

    private func alternativePlacement(app: AXUIElement, pid: pid_t, windowFrame: CGRect,
                                      editor: Editor, sizes: [CGSize], allowRetainedPosition: Bool = true)
        -> (frame: CGRect, surface: AXUIElement, bounds: CGRect)? {
        guard let snapshot = currentComposer else { return nil }
        let surface = snapshot.element
        let card = snapshot.bounds
        guard windowFrame.contains(card),
              attribute(surface, kAXRoleAttribute) as? String != kAXWindowRole else {
            _ = layoutIncomplete("card container unavailable")
            return nil
        }
        // Request forms may be rendered as sibling portals rather than children
        // of the normal composer. Require primary-window ownership and visible
        // containment in this card, instead of assuming a shared DOM parent.
        guard blockingInputs.contains(where: {
            belongsToMainWindow($0) &&
                (isDescendant($0, of: surface) || frame($0).map { card.contains($0) } == true)
        }) else {
            _ = layoutIncomplete("input outside primary card")
            return nil
        }
        let sizes = ComposerPlacement.preferredSizes(sizes, composerWidth: card.width, previousWidth: lastPlacedWidth)
        guard !sizes.isEmpty else { return nil }
        let extra = (sizes.map(\.height).max() ?? 28) + 8
        let region = CGRect(x: card.minX, y: max(windowFrame.minY, card.minY - extra),
                            width: card.width, height: card.maxY - max(windowFrame.minY, card.minY - extra))
        var scanRoot = surface
        var coversAbove = false
        var ancestor: AXUIElement? = surface
        for _ in 0..<12 {
            guard let node = ancestor else { break }
            if let bounds = frame(node), bounds.contains(region) {
                scanRoot = node
                coversAbove = true
                break
            }
            ancestor = element(attribute(node, kAXParentAttribute))
        }
        guard var occupied = occupiedRegions(in: scanRoot, region: region) else { return nil }
        occupied.append(contentsOf: gapBlockRects)
        if !coversAbove {
            occupied.append(CGRect(x: card.minX, y: region.minY, width: card.width, height: card.minY - region.minY))
        }
        let preferred = allowRetainedPosition && alternativeSurface.map { CFEqual($0, surface) } == true
            ? retainedFrame(in: windowFrame, size: sizes[0], composer: editor.frame) : nil
        for _ in 0..<4 {
            guard let candidate = ComposerPlacement.alternativeFrame(in: windowFrame, card: card,
                sizes: sizes, occupied: occupied, preferred: preferred) else {
                _ = layoutIncomplete("no blank rectangle (\(occupied.count) objects in \(card))")
                return nil
            }
            if gapIsClear(app: app, pid: pid, frame: candidate, checking: .content) {
                return (candidate, surface, card)
            }
            if observedSidebarHit || passRejection == .menuCovered || readPass.interrupted { return nil }
            occupied.append(contentsOf: gapBlockRects)
        }
        return nil
    }

    private func modelHit(app: AXUIElement, anchor: Indicator, editor: Editor,
                          window: CGRect) -> ComposerPlacement.ModelHit {
        var probes = 0
        var centerDocument: AXUIElement?
        var result = ComposerPlacement.modelVisibility(in: anchor.frame, sample: { point in
            probes += 1
            guard let hit = hitTest(app, at: point) else {
                if probes == 1 && !readPass.interrupted { presentationRecheck = .missingModelHit }
                return .unavailable
            }
            if isInSidebar(hit) { return .sidebar }
            if (isDescendant(hit, of: anchor.element) && belongsToMainWindow(hit)) ||
                confirmModelContainerHit(hit, anchor: anchor, editor: editor, window: window) {
                return .visible
            }
            guard attribute(hit, kAXRoleAttribute) as? String == kAXGroupRole,
                  let bounds = frame(hit), bounds.contains(anchor.frame), bounds.contains(editor.frame),
                  bounds.width >= window.width * 0.9, bounds.height >= window.height * 0.75,
                  belongsToMainWindow(hit), !readPass.interrupted else { return .obstructed }
            if probes == 1 { centerDocument = hit }
            return .broadMainGroup
        }, pairStillCurrent: { currentModelPairLabel(anchor: anchor, editor: editor) != nil })
        // Only when all three app probes saw the document, ask the system
        // once. A generic group, even the composer parent, is not enough.
        if result == .broadMainGroup, !readPass.interrupted {
            let point = CGPoint(x: anchor.frame.midX, y: anchor.frame.midY)
            probes += 1
            var owner: pid_t = 0
            if let hit = hitTest(AXUIElementCreateSystemWide(), at: point),
               AXUIElementGetPid(hit, &owner) == .success, owner == lookupPID {
                if isInSidebar(hit) {
                    result = .sidebar
                } else if isDescendant(hit, of: anchor.element), belongsToMainWindow(hit) {
                    result = currentModelPairLabel(anchor: anchor, editor: editor) != nil ? .visible : .unavailable
                } else if let centerDocument, CFEqual(hit, centerDocument) {
                    presentationRecheck = .model
                }
            }
        }
        if !readPass.interrupted, result != .visible || probes > 1 {
            // Diagnostics must not issue extra AX calls. A timeout in the old
            // ancestry dump could turn a completed hit test into an aborted pass.
            fallbackReport("visibility", "result=\(result) probes=\(probes)")
        }
        return result
    }

    private func currentModelPairLabel(anchor: Indicator, editor: Editor) -> String? {
        guard let label = anchorLabel(anchor.element, kind: .modelButton),
              frame(anchor.element) == anchor.frame, frame(editor.element) == editor.frame,
              !readPass.interrupted else { return nil }
        return label
    }

    private func confirmModelContainerHit(_ hit: AXUIElement, anchor: Indicator, editor: Editor,
                                          window: CGRect) -> Bool {
        guard let container = composerSnapshot(for: editor, indicator: anchor.frame),
              CFEqual(hit, container.element) else { return false }
        let anchorParent = element(attribute(anchor.element, kAXParentAttribute))
        let editorParent = element(attribute(editor.element, kAXParentAttribute))
        let sharedParent = anchorParent.map { CFEqual($0, hit) } == true &&
            editorParent.map { CFEqual($0, hit) } == true
        let hitBounds = frame(hit)
        let containsControls = hitBounds.map {
            window.contains($0) && $0.contains(anchor.frame) && $0.contains(editor.frame)
        } ?? false
        guard ComposerPlacement.verifiedModelContainerHit(role: attribute(hit, kAXRoleAttribute) as? String,
            sameContainer: true, sharedDirectParent: sharedParent, mainScope: belongsToMainWindow(hit),
            hidden: attribute(hit, "AXHidden") as? Bool, containsControls: containsControls),
            let label = currentModelPairLabel(anchor: anchor, editor: editor) else { return false }
        // The hit must be the very same live parent of both controls, not a
        // same-sized overlay or a higher window/group ancestor. Gap collision
        // checks and sidebar exclusion still run before any placement is applied.
        fallbackReport("visibility", "reason=verified-composer-parent loading=\(ComposerPlacement.isModelLoadingLabel(label)) container=\(CFHash(hit)) anchor=\(CFHash(anchor.element))")
        return true
    }

    private func isDescendant(_ element: AXUIElement, of ancestor: AXUIElement) -> Bool {
        var node: AXUIElement? = element
        for _ in 0..<24 {
            guard let current = node else { break }
            if CFEqual(current, ancestor) { return true }
            if attribute(current, kAXRoleAttribute) as? String == kAXWindowRole { return false }
            node = self.element(attribute(current, kAXParentAttribute))
        }
        return false
    }

    // Geometry only: never read text/answer values. Prune outside this card's
    // column, protect static content as well as controls, and fail closed if the
    // snapshot is incomplete while the UI is being rebuilt.
    private func occupiedRegions(in root: AXUIElement, region: CGRect) -> [CGRect]? {
        let leafRoles: Set<String> = [kAXStaticTextRole, kAXImageRole, kAXButtonRole, "AXLink", "AXHeading",
            kAXTextAreaRole, kAXTextFieldRole, kAXPopUpButtonRole, kAXMenuButtonRole,
            kAXCheckBoxRole, kAXRadioButtonRole, kAXSliderRole, kAXComboBoxRole, kAXMenuItemRole]
        var pending = [root]
        var occupied: [CGRect] = []
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        for _ in 0..<1000 {
            guard let node = pending.popLast() else { lastLayoutFailure = ""; return occupied }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return layoutIncomplete("time budget") }
            if paneOf(node) == .secondary || attribute(node, "AXHidden") as? Bool == true { continue }
            let bounds = frame(node)
            if let bounds, !bounds.intersects(region) { continue }
            guard let role = attribute(node, kAXRoleAttribute) as? String else { return layoutIncomplete("detached node") }
            if leafRoles.contains(role) {
                guard let bounds else { return layoutIncomplete("missing content bounds") }
                occupied.append(bounds)
                continue
            }
            if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children)
            }
        }
        return pending.isEmpty ? occupied : layoutIncomplete("node budget")
    }

    private func layoutIncomplete(_ reason: String) -> [CGRect]? {
        if reason != lastLayoutFailure {
            lastLayoutFailure = reason
            log.notice("Question card space scan incomplete: \(reason)")
        }
        return nil
    }

    private func recoverRoutes(in window: AXUIElement, windowFrame: CGRect) -> RouteRecovery {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.05
        var childLists: [ElementKey: [AXUIElement]] = [:]
        func children(_ node: AXUIElement) -> [AXUIElement] {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return [] }
            let key = ElementKey(element: node)
            if let known = childLists[key] { return known }
            let values = attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
            childLists[key] = values
            return values
        }
        func allowed(_ node: AXUIElement) -> Bool {
            ProcessInfo.processInfo.systemUptime < deadline && paneOf(node) != .secondary
        }
        let boundary: CGFloat?
        if let divider = cachedDivider, let rect = frame(divider), windowFrame.contains(rect),
           belongsToMainWindow(divider) {
            boundary = rect.midX
        } else {
            boundary = nil
        }
        var fallback: AXUIElement?
        for choice in routes.candidates(preferred: preferredRouteKind) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let route = choice.route
            guard let composer = route.container.resolve(from: window, children: children, isAllowed: allowed),
                  belongsToMainWindow(composer),
                  attribute(composer, kAXRoleAttribute) as? String != kAXWindowRole else { continue }
            if fallback == nil { fallback = composer }
            guard let editorNode = route.editor?.resolve(from: composer, children: children, isAllowed: allowed),
                  let ringNode = route.indicator?.resolve(from: composer, children: children, isAllowed: allowed),
                  let editor = makeEditor(editorNode, pane: .unmarked, windowFrame: windowFrame),
                  let indicator = contextIndicator(ringNode, role: attribute(ringNode, kAXRoleAttribute) as? String,
                      pane: .unmarked, windowFrame: windowFrame),
                  isDescendant(editorNode, of: composer), isDescendant(ringNode, of: composer),
                  let snapshot = composerSnapshot(for: editor, indicator: indicator.frame),
                  windowFrame.contains(snapshot.bounds) else { continue }
            let pair = mainControls(indicators: [indicator], editors: [editor],
                windowFrame: windowFrame, rightPaneBoundary: boundary)
            guard pair.indicator != nil, pair.editor != nil else { continue }
            if CFEqual(snapshot.element, composer) {
                resolvedRoute = (RouteOrigin(window: window, container: composer, editor: editorNode, indicator: ringNode), route)
            }
            passRouteHits += 1
            return RouteRecovery(composer: snapshot.element, editor: editor, indicator: indicator,
                source: "route-\(choice.kind.rawValue)")
        }
        return RouteRecovery(composer: fallback)
    }

    private func rememberRoute(window: AXUIElement, composer: ComposerSnapshot, editor: Editor,
                               indicator: Indicator, kind: ComposerPlacement.LayoutKind) {
        preferredRouteKind = kind
        guard attribute(composer.element, kAXRoleAttribute) as? String != kAXWindowRole else { return }
        let origin = RouteOrigin(window: window, container: composer.element,
                                 editor: editor.element, indicator: indicator.element)
        if capturedRouteOrigin?.matches(origin) == true, capturedRouteKind == kind {
            if let resolvedRoute, resolvedRoute.origin.matches(origin) { routes.record(resolvedRoute.route, for: kind) }
            return
        }
        let route: ComposerPlacement.ComposerRoute?
        if let resolvedRoute, resolvedRoute.origin.matches(origin) {
            route = resolvedRoute.route
        } else if let container = path(to: composer.element, from: window) {
            route = .init(container: container,
                editor: path(to: editor.element, from: composer.element),
                indicator: path(to: indicator.element, from: composer.element))
        } else {
            route = nil
        }
        guard let route else { return }
        routes.record(route, for: kind)
        let editorDepth = route.editor?.childIndices.count ?? -1
        let ringDepth = route.indicator?.childIndices.count ?? -1
        log.notice("Composer route cached: mode=\(kind.rawValue), container_depth=\(route.container.childIndices.count), editor_depth=\(editorDepth), ring_depth=\(ringDepth)")
        capturedRouteOrigin = origin
        capturedRouteKind = kind
    }

    private func path(to target: AXUIElement, from root: AXUIElement,
                      deadline: TimeInterval? = nil) -> ComposerPlacement.TreePath? {
        var current = target
        var reversed: [Int] = []
        for _ in 0..<40 {
            if CFEqual(current, root) { return .init(childIndices: reversed.reversed()) }
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return nil }
            guard let parent = element(attribute(current, kAXParentAttribute)),
                  let children = attribute(parent, kAXChildrenAttribute) as? [AXUIElement],
                  let index = children.firstIndex(where: { CFEqual($0, current) }) else { return nil }
            reversed.append(index)
            current = parent
        }
        return nil
    }

    private func composerContainer(for editor: Editor, indicator: CGRect) -> AXUIElement? {
        composerSnapshot(for: editor, indicator: indicator)?.element
    }

    private func composerSnapshot(for editor: Editor, indicator: CGRect) -> ComposerSnapshot? {
        containerPass.find(for: ElementKey(element: editor.element), editor: editor.element,
            editorFrame: editor.frame, indicator: indicator,
            parent: { self.element(self.attribute($0, kAXParentAttribute)) },
            bounds: { self.frame($0) }, allowed: { self.paneOf($0) != .secondary })
    }

    private var fallbackReports: [String: (text: String, at: TimeInterval)] = [:]
    private func fallbackReport(_ stage: String, _ detail: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = fallbackReports[stage], previous.text == detail, now - previous.at < 5 { return }
        fallbackReports[stage] = (detail, now)
        log.notice("Model fallback: stage=\(stage), \(detail)")
    }

    // Only model-like labels are retained. Never log arbitrary button text,
    // answer values, or conversation content from an accessibility tree.
    private func modelLabelDiagnostic(_ value: String?) -> String {
        guard let value else { return "absent" }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if ComposerPlacement.isModelLoadingLabel(text) ||
            ["gpt", "sol", "terra", "select model", "选择模型", "選擇模型"].contains(where: lower.hasPrefix) ||
            lower.first?.isNumber == true {
            return String(text.prefix(64)).debugDescription
        }
        return "other(length=\(text.count))"
    }

    private func anchorLabel(_ node: AXUIElement, kind: ComposerPlacement.AnchorKind) -> String? {
        let role = attribute(node, kAXRoleAttribute) as? String
        if kind == .nativeRing { return contextLabel(node, role: role) }
        guard [kAXButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole].contains(role ?? "") else { return nil }
        for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let label = attribute(node, name) as? String, ComposerPlacement.isModelButtonLabel(label) {
                let enabled = ComposerPlacement.isModelLoadingLabel(label) ? attribute(node, kAXEnabledAttribute) as? Bool : nil
                if ComposerPlacement.modelButtonIsEligible(label, isEnabled: enabled) { return label }
            }
        }
        return nil
    }

    private func cachedAnchorLabel(_ node: AXUIElement, kind: ComposerPlacement.AnchorKind) -> String? {
        let key = ElementKey(element: node)
        // The cached native pair immediately needs both identity and ownership
        // metadata. Share one live reply; geometry is still read after ownership.
        guard kind == .nativeRing, batchNativeIdentityEnabled, batchMetadataEnabled,
              !metadataPass.hasRole(for: key) else { return anchorLabel(node, kind: kind) }
        guard let result = readBatch(node, names: ComposerPlacement.nativeIdentityAttributes,
                                     operation: "native-identity") else { return nil }
        if result.error == .notImplemented || result.error == .attributeUnsupported {
            if result.error == .notImplemented { batchNativeIdentityEnabled = false }
            return anchorLabel(node, kind: kind)
        }
        guard result.error == .success, let values = result.value,
              let identity = ComposerPlacement.nativeIdentity(from: values as [CFTypeRef]) else { return nil }
        metadataPass.storeHierarchy(identity.hierarchy[...], for: key)
        sampleNativeIdentityBatches += 1
        return identity.label
    }

    private func recoverFooter(in window: CGRect) {
        guard !readPass.interrupted, let editor = cachedEditor else {
            fallbackReport("root", "reason=\(readPass.interrupted ? "interrupted" : "editor-missing")")
            return
        }
        var budget = ComposerPlacement.FooterSearchBudget()
        var parent = element(attribute(editor.element, kAXParentAttribute))
        for _ in 0..<5 {
            guard let node = parent else { fallbackReport("root", "reason=no-parent"); break }
            guard belongsToMainWindow(node) else { fallbackReport("root", "reason=scope-rejected"); break }
            guard let bounds = frame(node) else { fallbackReport("root", "reason=no-bounds"); break }
            // The smallest surrounding footer only; never search conversation text.
            if bounds.height > editor.frame.height + 180 {
                fallbackReport("root", "reason=too-tall editor=\(editor.frame) container=\(bounds)"); break
            }
            if bounds.contains(editor.frame), bounds.maxY >= editor.frame.maxY + 24 {
                beginPhase("footer-fallback")
                fallbackReport("root", "reason=scanning editor=\(editor.frame) container=\(bounds)")
                let controls = findControlsInComposer(node, windowFrame: window, allowModel: true, budget: &budget)
                nextModelScanAt = ProcessInfo.processInfo.systemUptime + 0.6
                if let foundEditor = controls.editor, CFEqual(foundEditor.element, editor.element),
                   let anchor = controls.indicator {
                    // Re-read the pair after discovery so layout animation cannot
                    // combine a new model position with an old editor position.
                    // The model control may change from loading to ready during
                    // discovery. Revalidate its identity before accepting fresh geometry.
                    let freshLabel = anchor.kind == .modelButton ? anchorLabel(anchor.element, kind: .modelButton) : anchor.label
                    guard let freshLabel,
                          let freshEditor = makeEditor(editor.element, pane: editor.pane, windowFrame: window),
                          let freshFrame = self.bounds(of: anchor.element, in: window),
                          ComposerPlacement.matchesComposer(indicator: freshFrame, editor: freshEditor.frame),
                          !readPass.interrupted else {
                        fallbackReport("accept", "reason=fresh-pair-invalid interrupted=\(readPass.interrupted)")
                        cachedIndicator = nil; return
                    }
                    fallbackReport("accept", "reason=accepted kind=\(anchor.kind) loading=\(ComposerPlacement.isModelLoadingLabel(freshLabel)) frame=\(freshFrame)")
                    cachedEditor = freshEditor
                    cachedIndicator = Indicator(element: anchor.element, frame: freshFrame, pane: anchor.pane,
                        label: freshLabel, readAt: ProcessInfo.processInfo.systemUptime, kind: anchor.kind)
                    cachedMainComposer = node
                    search = nil
                    return
                } else {
                    let sameEditor = controls.editor.map { CFEqual($0.element, editor.element) } ?? false
                    fallbackReport("accept", "reason=no-pair same_editor=\(sameEditor) anchor=\(controls.indicator != nil)")
                    // A nested editor wrapper can be tall enough to pass the
                    // geometry gate while its footer is a sibling. Expand only
                    // after a complete scan found this editor and no anchor.
                    guard ComposerPlacement.canSearchParentFooter(completed: controls.complete,
                        sameEditor: sameEditor, foundAnchor: controls.indicator != nil), budget.hasRoom() else { break }
                }
            }
            parent = element(attribute(node, kAXParentAttribute))
        }
        if cachedIndicator?.kind == .modelButton { cachedIndicator = nil }
    }

    private func contextIndicator(_ current: AXUIElement, role: String?,
                                  pane: ComposerPlacement.Pane, windowFrame: CGRect,
                                  knownLabels: ComposerPlacement.ButtonLabels? = nil) -> Indicator? {
        guard let label = contextLabel(current, role: role, knownLabels: knownLabels), let bounds = bounds(of: current, in: windowFrame) else { return nil }
        let readAt = ProcessInfo.processInfo.systemUptime
        guard belongsToMainWindow(current) else { return nil }
        return Indicator(element: current, frame: bounds, pane: pane, label: label, readAt: readAt)
    }

    private func bounds(of node: AXUIElement, in window: CGRect) -> CGRect? {
        guard let rect = frame(node), window.contains(rect) else { return nil }
        return rect
    }

    private func contextLabel(_ current: AXUIElement, role: String?,
                              knownLabels: ComposerPlacement.ButtonLabels? = nil) -> String? {
        guard let role, role == kAXImageRole || role == kAXButtonRole else { return nil }
        if let knownLabels { return knownLabels.nativeLabel }
        for name in [kAXDescriptionAttribute, kAXTitleAttribute] {
            if let label = attribute(current, name) as? String,
               ComposerPlacement.isContextIndicator(label) { return label }
        }
        return nil
    }

    private func paneOf(_ element: AXUIElement) -> ComposerPlacement.Pane {
        for name in ["AXDOMIdentifier", kAXIdentifierAttribute] {
            let pane = ComposerPlacement.pane(forDOMIdentifier: attribute(element, name) as? String)
            if pane != .unmarked { return pane }
        }
        return .unmarked
    }

    private func belongsToMainWindow(_ current: AXUIElement) -> Bool {
        let previousDepth = ownershipDepth
        defer { ownershipDepth = previousDepth }
        var depth = 0
        return scopePass.belongs(ElementKey(element: current), classify: { key in
            self.ownershipDepth = depth
            depth += 1
            let node = key.element
            if self.paneOf(node) == .secondary {
                _ = self.rejectScope("secondary")
                return .excluded
            }
            if self.attribute(node, "AXHidden") as? Bool == true {
                _ = self.rejectScope("hidden")
                return .excluded
            }
            if self.cachedWindow.map({ CFEqual($0, node) }) == true { return .root }
            if self.attribute(node, kAXRoleAttribute) as? String == kAXWindowRole {
                _ = self.rejectScope("window-proxy")
                return .excluded
            }
            return .unresolved
        }, parent: { key in
            self.element(self.attribute(key.element, kAXParentAttribute)).map { ElementKey(element: $0) }
        })
    }

    private func rejectScope(_ reason: String) -> Bool {
        scopeRejections[reason, default: 0] += 1
        return false
    }

    private func rediscoverEditor(app: AXUIElement, windowFrame: CGRect) -> Editor? {
        guard !readPass.interrupted, !sidebarCoverage.hidden, !hasSecondaryPane,
              preferredRouteKind == .normal, alternativeSurface == nil,
              lastAlignedWindow == windowFrame,
              let composer = lastAlignedComposer, let previous = lastEditorFrame else { return nil }
        // The old position is only a search hint. Require a live textarea
        // under the same composer, and read its bounds before using it.
        let point = CGPoint(x: previous.midX, y: previous.midY)
        guard let hit = hitTest(app, at: point) else { return nil }
        var current = hit
        for _ in 0..<4 {
            if CFEqual(current, composer) || paneOf(current) == .secondary { return nil }
            if let editor = makeEditor(current, pane: .unmarked, windowFrame: windowFrame) {
                guard editor.frame.contains(point), isDescendant(editor.element, of: composer),
                      !readPass.interrupted else { return nil }
                return editor
            }
            guard let parent = element(attribute(current, kAXParentAttribute)) else { return nil }
            current = parent
        }
        return nil
    }

    private func makeEditor(_ current: AXUIElement, pane: ComposerPlacement.Pane,
                            windowFrame: CGRect) -> Editor? {
        guard pane != .secondary,
              attribute(current, kAXRoleAttribute) as? String == kAXTextAreaRole,
              let bounds = frame(current), windowFrame.contains(bounds),
              belongsToMainWindow(current) else { return nil }
        return Editor(element: current, frame: bounds, pane: pane)
    }

    private func mainControls(indicators: [Indicator], editors: [Editor], windowFrame: CGRect,
                              rightPaneBoundary: CGFloat?) -> (indicator: Indicator?, editor: Editor?) {
        if let pair = ComposerPlacement.mainControlIndices(
            indicators: indicators.map { ($0.frame, $0.pane) },
            editors: editors.map { ($0.frame, $0.pane) },
            in: windowFrame, rightPaneBoundary: rightPaneBoundary) {
            return (indicators[pair.indicator], editors[pair.editor])
        }
        return (nil, nil)
    }

    private func findControlsInComposer(_ composer: AXUIElement, windowFrame: CGRect, allowModel: Bool = false,
        budget: inout ComposerPlacement.FooterSearchBudget) -> (indicator: Indicator?, editor: Editor?, complete: Bool) {
        let startingBatches = footerLabelBatchReads
        let startingSingles = footerLabelSingleReads
        var pending = [composer]
        var indicators: [Indicator] = []
        var editors: [Editor] = []
        var visited = 0
        var buttons: [String] = []
        var selection = "none"
        defer {
            if allowModel {
                fallbackReport("scan", "nodes=\(visited) complete=\(pending.isEmpty) interrupted=\(readPass.interrupted) editors=\(editors.count) rings=\(indicators.filter { $0.kind == .nativeRing }.count) models=\(indicators.filter { $0.kind == .modelButton }.count) selected=\(selection) label_batches=\(footerLabelBatchReads - startingBatches) label_singles=\(footerLabelSingleReads - startingSingles) buttons=\(buttons.joined(separator: ";"))")
            }
        }
        while !pending.isEmpty, !readPass.interrupted, budget.take(), let current = pending.popLast() {
            visited += 1
            guard let role = attribute(current, kAXRoleAttribute) as? String else { continue }
            if paneOf(current) == .secondary {
                continue
            }
            var knownLabels: ComposerPlacement.ButtonLabels?
            if allowModel, [kAXButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole].contains(role) {
                guard let labels = footerButtonLabels(current) else {
                    // An incomplete label batch cannot establish native-ring absence.
                    selection = "labels-unavailable"
                    return (nil, nil, false)
                }
                knownLabels = labels
            }
            if let candidate = contextIndicator(current, role: role, pane: .main, windowFrame: windowFrame,
                                                knownLabels: knownLabels) {
                indicators.append(candidate)
            } else if let knownLabels {
                let labels = knownLabels.values
                let label = knownLabels.modelLabel
                let loading = label.map(ComposerPlacement.isModelLoadingLabel) ?? false
                let enabled = loading ? attribute(current, kAXEnabledAttribute) as? Bool : nil
                let eligible = label.map { ComposerPlacement.modelButtonIsEligible($0, isEnabled: enabled) } ?? false
                // Rejected labels need no geometry, including for diagnostics.
                let bounds = eligible ? frame(current) : nil
                let scoped = eligible && belongsToMainWindow(current)
                let reason = label == nil ? "label-mismatch" : !eligible ? "loading-state-unconfirmed" : bounds == nil ? "missing-frame" :
                    !windowFrame.contains(bounds!) ? "outside-window" : !scoped ? "scope-rejected" : "candidate"
                if buttons.count < 12 {
                    buttons.append("\(role):\(reason):loading=\(loading):enabled=\(String(describing: enabled)):labels=\(labels.map(modelLabelDiagnostic).joined(separator: "/")):frame=\(String(describing: bounds))")
                }
                if let label, let bounds, eligible, windowFrame.contains(bounds), scoped {
                    indicators.append(Indicator(element: current, frame: bounds, pane: .main, label: label,
                        readAt: ProcessInfo.processInfo.systemUptime, kind: .modelButton))
                }
            }
            if role == kAXTextAreaRole, let editor = makeEditor(current, pane: .main, windowFrame: windowFrame) {
                editors.append(editor)
            }
            if !indicators.isEmpty && !editors.isEmpty {
                if let pair = ComposerPlacement.footerControlIndices(
                    anchors: indicators.map { ($0.frame, $0.pane, $0.kind) },
                    editors: editors.map { ($0.frame, $0.pane) }, in: windowFrame, scanComplete: false) {
                    selection = "native-ring"
                    return (indicators[pair.indicator], editors[pair.editor], false)
                }
            }
            if role == kAXTextAreaRole || role == kAXStaticTextRole { continue }
            if let children = attribute(current, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children)
            }
        }
        let complete = pending.isEmpty && !readPass.interrupted
        if let pair = ComposerPlacement.footerControlIndices(
            anchors: indicators.map { ($0.frame, $0.pane, $0.kind) },
            editors: editors.map { ($0.frame, $0.pane) }, in: windowFrame,
            scanComplete: complete) {
            selection = String(describing: indicators[pair.indicator].kind)
            return (indicators[pair.indicator], editors[pair.editor], complete)
        }
        return (nil, complete && editors.count == 1 ? editors.first : nil, complete)
    }

    private func findMainIndicator(in window: AXUIElement, windowFrame: CGRect) -> (indicator: Indicator?, hasSecondaryPane: Bool) {
        var region = CGRect(x: windowFrame.minX, y: max(windowFrame.minY, windowFrame.maxY - 200),
                            width: windowFrame.width, height: min(200, windowFrame.height))
        if let previous = alignment.indicatorFrame(in: windowFrame, composer: cachedEditor?.frame) {
            region = region.union(CGRect(x: windowFrame.minX, y: previous.midY - 100,
                                         width: windowFrame.width, height: 200).intersection(windowFrame))
        }
        var scan = search.flatMap { $0.windowFrame == windowFrame ? $0 : nil }
            ?? Search(windowFrame: windowFrame, pending: [(window, .unmarked)], region: region)
        if scan.visited == 0, let divider = cachedDivider,
           let bounds = frame(divider), windowFrame.contains(bounds), belongsToMainWindow(divider) {
            scan.rightPaneBoundary = bounds.midX
            scan.hasSecondaryPane = true
        }
        // Continue bounded work on the next recovery pass for long conversations.
        defer { search = scan.pending.isEmpty ? nil : scan }
        let deadline = Date().addingTimeInterval(0.06)
        for _ in 0..<120 {
            // A model-only footer needs the complete tree pass. A small AX
            // tree can finish it now, within the SAME node and time budgets.
            if scan.pending.isEmpty && scan.spatialOnly && cachedEditor == nil && scan.editors.count == 1 &&
                scan.candidates.isEmpty && !scan.hasSecondaryPane && !readPass.interrupted {
                scan.beginFullSearch(in: window)
            }
            guard Date() < deadline, let (current, parentPane) = scan.pending.popLast() else { break }
            scan.visited += 1
            let discovery = scan.spatialOnly ? discoverySample(current) : nil
            guard let role = attribute(current, kAXRoleAttribute) as? String else { continue }
            var pane = parentPane
            if role == kAXGroupRole || role == kAXTabGroupRole || role == "AXTabPanel" {
                let ownPane = paneOf(current)
                if ownPane == .secondary {
                    scan.hasSecondaryPane = true
                    if attribute(current, "AXHidden") as? Bool != true { scan.sawVisibleSidebar = true }
                    continue
                }
                if ownPane == .main {
                    pane = .main
                    scan.hasMainPane = true
                    cachedMainPane = current
                }
            }
            // This is a discovery pass only. A full traversal remains available
            // when a centered/new composer is outside the previous footer band.
            if scan.spatialOnly,
               !ComposerPlacement.intersectsComposerRegion(discovery.map(\.bounds) ?? frame(current), region: scan.region) { continue }
            if role == "AXSplitter" || role == "AXSeparator" {
                let labels = ["Resize workspace panes", "调整工作空间窗格大小", "調整工作區窗格大小"]
                if [kAXTitleAttribute, kAXDescriptionAttribute].contains(where: { name in
                    (attribute(current, name) as? String).map(labels.contains) ?? false
                }), let divider = frame(current), windowFrame.contains(divider), divider.height > divider.width {
                    scan.rightPaneBoundary = divider.midX
                    cachedDivider = current
                    scan.hasSecondaryPane = true
                }
            }
            var foundControl = false
            if let candidate = contextIndicator(current, role: role, pane: pane, windowFrame: windowFrame) {
                scan.candidates.append(candidate)
                foundControl = true
            }
            // Text leaves and editors contain no toolbar indicators. Skip their
            // descendants so a long transcript cannot starve the composer search.
            if role == kAXTextAreaRole {
                scan.editorCandidates += 1
                if let editor = makeEditor(current, pane: pane, windowFrame: windowFrame) {
                    scan.editors.append(editor)
                    foundControl = true
                }
            }
            if foundControl, !scan.candidates.isEmpty, !scan.editors.isEmpty {
                let controls = refreshedControls(scan, windowFrame: windowFrame)
                if let indicator = controls.indicator, let editor = controls.editor {
                    // Both controls are in the primary window, outside every
                    // secondary-pane ancestor, and share the composer row.
                    // The remaining transcript cannot improve this anchor.
                    cachedEditor = editor
                    hasMainEditor = true
                    scan.pending.removeAll()
                    let elapsed = Int((ProcessInfo.processInfo.systemUptime - scan.startedAt) * 1000)
                    log.notice("Located primary pair: nodes=\(scan.visited), elapsed_ms=\(elapsed)")
                    scopeRejections = [:]
                    return (indicator, scan.hasSecondaryPane)
                }
            }
            if role == kAXStaticTextRole || role == kAXTextAreaRole { continue }
            if let children = attribute(current, kAXChildrenAttribute) as? [AXUIElement] {
                // The composer normally follows the transcript in the document.
                scan.pending.append(contentsOf: children.map { ($0, pane) })
            }
        }
        guard scan.pending.isEmpty else { return (nil, scan.hasSecondaryPane) }
        if scan.spatialOnly {
            scan.beginFullSearch(in: window)
            return (nil, scan.hasSecondaryPane)
        }
        if scan.rightPaneBoundary == nil { cachedDivider = nil }
        if !readPass.interrupted {
            completedEditorScan = PlacementEditorScan(candidates: scan.editorCandidates,
                accepted: scan.editors.count, secondary: scan.hasSecondaryPane)
        }
        // Pane dragging can reflow controls while a bounded search is in flight.
        // Refresh both halves of the anchor before pairing them.
        let controls = refreshedControls(scan, windowFrame: windowFrame)
        if let editor = controls.editor { cachedEditor = editor }
        else if let index = ComposerPlacement.mainEditorIndex(scan.editors.map { ($0.frame, $0.pane) },
            in: windowFrame, rightPaneBoundary: scan.rightPaneBoundary) {
            let editor = scan.editors[index]
            cachedEditor = makeEditor(editor.element, pane: editor.pane, windowFrame: windowFrame)
        }
        hasMainEditor = cachedEditor != nil
        if !readPass.interrupted {
            let wasHidden = sidebarCoverage.hidden
            sidebarCoverage.completedSearch(sidebarOnly: scan.sawVisibleSidebar && !hasMainEditor &&
                controls.indicator == nil, at: ProcessInfo.processInfo.systemUptime)
            if !wasHidden && sidebarCoverage.hidden { log.notice("Main composer covered: sidebar-only-search") }
        }
        let rejected = scopeRejections.keys.sorted().map { "\($0)=\(scopeRejections[$0]!)" }.joined(separator: ",")
        scopeRejections = [:]
        let summary = "nodes=\(scan.visited), candidates=\(scan.candidates.count), composer=\(hasMainEditor), secondary=\(scan.hasSecondaryPane), rejected=\(rejected)"
        if summary != lastScanSummary {
            lastScanSummary = summary
            log.notice("Completed locator search: \(summary)")
        }
        if !scan.hasMainPane { cachedMainPane = nil }
        return (controls.indicator.map { candidate in
            return Indicator(element: candidate.element, frame: candidate.frame, pane: .main, label: candidate.label,
                             readAt: candidate.readAt)
        }, scan.hasSecondaryPane)
    }

    private func refreshedControls(_ scan: Search, windowFrame: CGRect) -> (indicator: Indicator?, editor: Editor?) {
        let editors = scan.editors.compactMap {
            makeEditor($0.element, pane: $0.pane, windowFrame: windowFrame)
        }
        let indicators = scan.candidates.compactMap {
            contextIndicator($0.element, role: attribute($0.element, kAXRoleAttribute) as? String,
                             pane: $0.pane, windowFrame: windowFrame)
        }
        return mainControls(indicators: indicators, editors: editors,
            windowFrame: windowFrame, rightPaneBoundary: scan.rightPaneBoundary)
    }

    private func noteCovered(_ reason: String) {
        if reason == "sidebar-at-model" || reason == "sidebar-at-overlay" || reason == "sidebar-at-question-card" {
            observedSidebarHit = true
        }
        if !sidebarCoverage.hidden { log.notice("Main composer covered: \(reason)") }
        sidebarCoverage.noteSidebarHit()
    }

    private func isInSidebar(_ hit: AXUIElement) -> Bool {
        ancestorObstruction(of: hit) == .sidebarCovered
    }

    private func ancestorObstruction(of hit: AXUIElement, menuAt point: CGPoint? = nil) -> PlacementRejection? {
        var current: AXUIElement? = hit
        for _ in 0..<40 {
            guard let node = current, !readPass.interrupted else { break }
            let knownMain = scopePass.knownMain(ElementKey(element: node))
            if knownMain && point == nil { break }
            if !knownMain && paneOf(node) == .secondary { return .sidebarCovered }
            let role = attribute(node, kAXRoleAttribute) as? String
            if role == kAXWindowRole { break }
            // Menu rows can wrap their hit targets in several groups. Check
            // the same ancestors already read for sidebar ownership.
            if let point, role == kAXMenuRole || role == kAXMenuItemRole,
               frame(node).map({ $0.contains(point) }) == true {
                return .menuCovered
            }
            current = element(attribute(node, kAXParentAttribute))
        }
        return nil
    }

    private enum GapCheck: String { case toolbar, content, retained }

    private func overlapsOpenMenu(_ area: CGRect, pid: pid_t) -> Bool {
        guard !openMenus.isEmpty else { return false }
        if menuFrames == nil {
            menuFrames = openMenus.compactMap { node in
                var owner: pid_t = 0
                guard AXUIElementGetPid(node, &owner) == .success, owner == pid,
                      attribute(node, kAXRoleAttribute) as? String == kAXMenuRole,
                      attribute(node, "AXHidden") as? Bool != true else { return nil }
                return frame(node)
            }
        }
        return menuFrames?.contains(where: { $0.intersects(area) }) == true
    }

    private func gapIsClear(app: AXUIElement, pid: pid_t, frame: CGRect, checking: GapCheck) -> Bool {
        guard passRejection != .menuCovered else { return false }
        // A popup's own bounds can prove occlusion even when point lookup
        // returns an underlying document or toolbar element.
        if overlapsOpenMenu(frame, pid: pid) {
            gapTrace?.menuProbe = "event"
            noteRejection(.menuCovered)
            return false
        }
        var mainHit = false
        var interactiveRoles = [kAXButtonRole, "AXLink", kAXTextFieldRole, kAXTextAreaRole,
                                kAXPopUpButtonRole, kAXMenuButtonRole, kAXCheckBoxRole]
        if checking == .content { interactiveRoles += [kAXStaticTextRole, kAXImageRole, "AXHeading"] }
        let ys = checking == .content ? [frame.minY + 4, frame.midY, frame.maxY - 4] : [frame.midY]
        let points = ys.flatMap { y in [frame.minX + 4, frame.midX, frame.maxX - 4].map { CGPoint(x: $0, y: y) } }
        for point in points {
            guard !readPass.interrupted else { return false }
            gapTrace?.points += 1
            guard var current = hitTest(app, at: point) else {
                if readPass.interrupted { return false }
                continue
            }
            var owner: pid_t = 0
            guard AXUIElementGetPid(current, &owner) == .success, owner == pid else { continue }
            gapTrace?.hits += 1
            switch ancestorObstruction(of: current, menuAt: point) {
            case .sidebarCovered: noteCovered("sidebar-at-overlay"); return false
            case .menuCovered:
                gapTrace?.menuProbe = checking.rawValue
                noteRejection(.menuCovered)
                return false
            default: break
            }
            if sidebarCoverage.hidden && !mainHit { mainHit = belongsToMainWindow(current) }
            // The old position is probed for occlusion diagnostics only.
            if checking == .retained { continue }
            for _ in 0..<4 {
                let role = attribute(current, kAXRoleAttribute) as? String ?? ""
                if interactiveRoles.contains(role),
                   let bounds = self.frame(current), bounds.contains(point) {
                    if checking == .toolbar, let ring = cachedIndicator, ring.kind == .nativeRing,
                       CFEqual(current, ring.element), bounds != ring.frame { ringBlockedGap = true }
                    gapBlocks.append("role=\(role), bounds=\(bounds), overlay=\(frame)")
                    gapBlockRects.append(bounds)
                    if role == kAXTextAreaRole || role == kAXTextFieldRole {
                        blockingInputs.append(current)
                    }
                    return false
                }
                guard let parent = element(attribute(current, kAXParentAttribute)) else { break }
                current = parent
            }
        }
        return !readPass.interrupted && (!sidebarCoverage.hidden || mainHit)
    }

    private struct DiscoverySample { let bounds: CGRect? }

    // The spatial search immediately needs both sets of attributes. Only use
    // this geometry for pruning; selected controls get fresh final frames.
    private func discoverySample(_ node: AXUIElement) -> DiscoverySample? {
        let key = ElementKey(element: node)
        guard batchDiscoveryEnabled, batchMetadataEnabled, batchGeometryEnabled,
              !metadataPass.hasRole(for: key),
              let result = readBatch(node, names: ComposerPlacement.discoveryAttributes, operation: "spatial-node") else { return nil }
        if result.error == .notImplemented || result.error == .attributeUnsupported {
            batchDiscoveryEnabled = false
            return nil
        }
        guard result.error == .success, let array = result.value else { return nil }
        let values = array as [CFTypeRef]
        guard values.count == ComposerPlacement.discoveryAttributes.count else { return nil }
        metadataPass.storeHierarchy(values.dropLast(2), for: key)
        sampleDiscoveryBatches += 1
        return DiscoverySample(bounds: ComposerPlacement.geometry(from: Array(values.suffix(2))))
    }

    private func frame(_ element: AXUIElement) -> CGRect? {
        ComposerPlacement.readGeometry(batch: {
            guard self.batchGeometryEnabled else {
                self.passGeometryFallbacks += 1
                return .unsupported
            }
            guard let result = self.readBatch(element, names: [kAXPositionAttribute, kAXSizeAttribute],
                                             operation: "geometry") else { return .unavailable }
            self.passGeometryBatches += 1
            switch result.error {
            case .success:
                guard let values = result.value else { return .unavailable }
                return .values(values as [CFTypeRef])
            case .notImplemented:
                self.batchGeometryEnabled = false
                self.passGeometryFallbacks += 1
                self.log.notice("Batch geometry unsupported; using compatible individual reads")
                return .unsupported
            case .attributeUnsupported:
                self.passGeometryFallbacks += 1
                return .unsupported
            default: return .unavailable
            }
        }, single: { self.attribute(element, $0) })
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        guard !readPass.interrupted else { return nil }
        let result = metadataPass.value(for: ElementKey(element: element), name: name,
            batch: { self.hierarchyBatch(element, names: $0) }, single: { self.singleAttribute(element, name) })
        if result.reused { passCacheHits += 1 }
        return result.value
    }

    private func singleAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        let result = performRead(name, target: element) {
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            return (error, value)
        }
        return result?.error == .success ? result?.value : nil
    }

    private func footerButtonLabels(_ element: AXUIElement) -> ComposerPlacement.ButtonLabels? {
        ComposerPlacement.readButtonLabels(batch: {
            guard self.batchButtonLabelsEnabled else { return .unsupported }
            guard let result = self.readBatch(element, names: ComposerPlacement.buttonLabelAttributes,
                                             operation: "footer-labels") else { return .unavailable }
            self.footerLabelBatchReads += 1
            switch result.error {
            case .success:
                guard let values = result.value else { return .unavailable }
                return .values(values as [CFTypeRef])
            case .notImplemented:
                self.batchButtonLabelsEnabled = false
                return .unsupported
            case .attributeUnsupported: return .unsupported
            default: return .unavailable
            }
        }, single: { name in
            guard !self.readPass.interrupted else { return nil }
            self.footerLabelSingleReads += 1
            return self.attribute(element, name)
        })
    }

    private func hierarchyBatch(_ element: AXUIElement, names: [String]) -> ComposerPlacement.AttributeBatch {
        guard batchMetadataEnabled else {
            passMetadataFallbacks += 1
            return .unsupported
        }
        let began = ProcessInfo.processInfo.systemUptime
        guard let result = readBatch(element, names: names, operation: "hierarchy") else { return .unavailable }
        if passPhase == "anchors", ProcessInfo.processInfo.systemUptime - began >= 0.016 || result.error == .cannotComplete {
            // Inspect this call's existing result only; never perform diagnostic AX reads.
            let values = result.value.map { $0 as [CFTypeRef] } ?? []
            let fields = Dictionary(uniqueKeysWithValues: zip(names, values))
            let rawRole = fields[kAXRoleAttribute] as? String
            let role = rawRole.flatMap { $0.hasPrefix("AX") && $0.count <= 64 ? $0 : nil } ?? "unavailable"
            let parent = self.element(fields[kAXParentAttribute]).map { String(CFHash($0)) } ?? "unavailable"
            let hidden = (fields["AXHidden"] as? Bool).map { String($0) } ?? "unavailable"
            let pane = names.reduce(ComposerPlacement.Pane.unmarked) { result, name in
                guard result == .unmarked, name == "AXDOMIdentifier" || name == kAXIdentifierAttribute else { return result }
                return ComposerPlacement.pane(forDOMIdentifier: fields[name] as? String)
            }
            let tag = readTargetTag(element)
            diagnostics.record("Anchor hierarchy reply: at=\(Int(began * 1000)) context=\(self.passReadContext) target=\(tag) depth=\(self.ownershipDepth ?? -1) role=\(role) parent=\(parent) hidden=\(hidden) pane=\(String(describing: pane)) returned=\(values.count) error=\(result.error.rawValue)")
        }
        passMetadataBatches += 1
        switch result.error {
        case .success:
            guard let values = result.value else { return .unavailable }
            return .values(values as [CFTypeRef])
        case .notImplemented:
            batchMetadataEnabled = false
            passMetadataFallbacks += 1
            log.notice("Batch hierarchy unsupported; using compatible individual reads")
            return .unsupported
        case .attributeUnsupported:
            passMetadataFallbacks += 1
            return .unsupported
        default: return .unavailable
        }
    }

    private func readBatch(_ element: AXUIElement, names: [String], operation: String) ->
        (error: AXError, value: CFArray?)? {
        performRead(operation, target: element) {
            var values: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(element, names as CFArray,
                AXCopyMultipleAttributeOptions(rawValue: 0), &values)
            if self.passPhase == "window", self.passWindowReplies.count < 12 {
                let detail = ComposerPlacement.batchReadDiagnostic(error, names: names,
                    values: values.map { $0 as [CFTypeRef] })
                self.passWindowReplies.append("operation=\(operation) \(detail)")
            }
            let effective = ComposerPlacement.effectiveBatchError(error, values: values.map { $0 as [CFTypeRef] })
            return (effective, values)
        }
    }

    private func hitTest(_ app: AXUIElement, at point: CGPoint) -> AXUIElement? {
        let result = performRead("hit-test") {
            var hit: AXUIElement?
            let error = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit)
            return (error, hit)
        }
        return result?.error == .success ? result?.value : nil
    }

    private func withReadContext<T>(_ context: String, _ body: () -> T) -> T {
        let previous = passReadContext
        passReadContext = context
        defer { passReadContext = previous }
        return body()
    }

    private func readTargetTag(_ element: AXUIElement?) -> String {
        guard let element else { return "none" }
        let candidates: [(String, AXUIElement?)] = [
            ("cached-editor", cachedEditor?.element), ("cached-anchor", cachedIndicator?.element),
            ("composer", cachedMainComposer), ("main-pane", cachedMainPane), ("window", cachedWindow)]
        let name = candidates.first { $0.1.map { CFEqual($0, element) } == true }?.0 ?? "ancestor-or-other"
        return "\(name)#\(CFHash(element))"
    }

    private func performRead<Value>(_ operation: String, target: AXUIElement? = nil,
                                    _ request: () -> (AXError, Value?)) ->
        (error: AXError, value: Value?)? {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let cpuStart = (passPhase == "window" || passPhase == "anchors") ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : nil
        guard let result = readPass.perform(request) else { return nil }
        passReads += 1
        let elapsed = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        passReadMilliseconds += elapsed
        if passPhase == "window", passWindowCalls.count < 12 {
            let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let cpu = cpuStart.flatMap { start in
                start > 0 && cpuEnd >= start ? Double(cpuEnd - start) / 1_000_000 : nil
            }
            let cpuText = cpu.map { String(format: "%.2f", $0) } ?? "unknown"
            passWindowCalls.append("\(operation):\(Int(elapsed))ms:error=\(result.error.rawValue):value=\(result.value != nil):cpu_ms=\(cpuText)")
        }
        if elapsed > passMaxCallMilliseconds {
            passMaxCallMilliseconds = elapsed
            passMaxCallOperation = operation
            passMaxCallPhase = passPhase
        }
        if passPhase == "anchors", elapsed >= 16 || result.error == .cannotComplete {
            let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let cpuText = cpuStart.flatMap { $0 > 0 && cpuEnd >= $0 ? Double(cpuEnd - $0) / 1_000_000 : nil }
                .map { String(format: "%.2f", $0) } ?? "unknown"
            let tag = readTargetTag(target)
            diagnostics.record("Anchor read detail: operation=\(operation) context=\(self.passReadContext) target=\(tag) read_index=\(self.passReads) at=\(Int(startedAt * 1000)) wall_ms=\(Int(elapsed)) cpu_ms=\(cpuText) error=\(result.error.rawValue) value=\(result.value != nil)")
        }
        return result
    }

    private func beginPhase(_ name: String) {
        let now = ProcessInfo.processInfo.systemUptime
        passPhaseTimes[passPhase, default: 0] += (now - passPhaseStarted) * 1000
        passPhase = name
        passPhaseStarted = now
    }

    private func recordPass(startedAt: TimeInterval) {
        beginPhase("finished")
        let elapsed = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        let windowMilliseconds = Int(passPhaseTimes["window", default: 0])
        if windowMilliseconds >= 30 || readPass.interrupted || windowLookupContext.hasPrefix("trigger=recovery ") {
            let calls = passWindowCalls.joined(separator: ",")
            diagnostics.record("Window lookup detail: \(self.windowLookupContext) source=\(self.windowReadSource) selected=\(self.windowSelection) window_ms=\(windowMilliseconds) calls=[\(calls)]")
            for reply in passWindowReplies {
                diagnostics.record("Window read reply: \(reply)")
            }
        }
        if elapsed >= 45 || readPass.interrupted {
            let phases = passPhaseTimes.sorted { $0.key < $1.key }
                .map { "\($0.key)=\(Int($0.value))" }.joined(separator: ",")
            diagnostics.record("Placement slow pass: elapsed_ms=\(Int(elapsed)), max_call_ms=\(Int(self.passMaxCallMilliseconds)), operation=\(self.passMaxCallOperation), stage=\(self.passMaxCallPhase), interrupted=\(self.readPass.interrupted), validated=\(self.passPlacementValidated), reads=\(self.passReads), phases=\(phases) read_wall_ms=\(Int(self.passReadMilliseconds)) non_read_wall_ms=\(Int(max(0, elapsed - self.passReadMilliseconds)))")
        }
        sampleCount += 1
        sampleMilliseconds += elapsed
        sampleMaxMilliseconds = max(sampleMaxMilliseconds, elapsed)
        sampleReads += passReads
        sampleCacheHits += passCacheHits
        sampleGeometryBatches += passGeometryBatches
        sampleGeometryFallbacks += passGeometryFallbacks
        sampleContainerBuilds += containerPass.builds
        sampleRouteHits += passRouteHits
        sampleMetadataBatches += passMetadataBatches
        sampleMetadataFallbacks += passMetadataFallbacks
        guard sampleCount >= 8 else { return }
        let mean = Int(sampleMilliseconds / Double(sampleCount))
        let worst = Int(sampleMaxMilliseconds)
        let reads = sampleReads / sampleCount
        let hits = sampleCacheHits / sampleCount
        let batches = sampleGeometryBatches / sampleCount
        let metadataBatches = sampleMetadataBatches / sampleCount
        if sampleDiscoveryBatches > 0 {
            diagnostics.record("Spatial search batched hierarchy and bounds: nodes=\(self.sampleDiscoveryBatches)")
            sampleDiscoveryBatches = 0
        }
        if sampleNativeIdentityBatches > 0 {
            diagnostics.record("Native identity batches: count=\(self.sampleNativeIdentityBatches) samples=\(self.sampleCount); geometry remains fresh after ownership", routineKind: .placementIdentity)
            sampleNativeIdentityBatches = 0
        }
        diagnostics.record("Placement work: samples=\(self.sampleCount), avg_ms=\(mean), max_ms=\(worst), avg_ax_reads=\(reads), avg_reused=\(hits), avg_geometry_batches=\(batches), geometry_fallbacks=\(self.sampleGeometryFallbacks), container_builds=\(self.sampleContainerBuilds), route_hits=\(self.sampleRouteHits), avg_hierarchy_batches=\(metadataBatches), hierarchy_fallbacks=\(self.sampleMetadataFallbacks)", routineKind: worst < 45 && sampleGeometryFallbacks == 0 && sampleMetadataFallbacks == 0 ? .placementWork : nil)
        sampleCount = 0
        sampleMilliseconds = 0
        sampleMaxMilliseconds = 0
        sampleReads = 0
        sampleCacheHits = 0
        sampleGeometryBatches = 0
        sampleGeometryFallbacks = 0
        sampleContainerBuilds = 0
        sampleRouteHits = 0
        sampleMetadataBatches = 0
        sampleMetadataFallbacks = 0
    }

    private func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value = value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
