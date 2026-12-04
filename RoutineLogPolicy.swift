import Foundation

// Logging only: fixed categories, no timers, queries or scheduling decisions.
// Each owner calls this on its existing serial diagnostic queue.
struct RoutineLogPolicy {
    enum Kind: String, CaseIterable {
        case quotaStart, quotaEnd, quotaUnchanged, placementAligned, placementWork, placementIdentity
    }
    private struct Window {
        var since: TimeInterval
        var count = 0
        var lastSampleMS: Double?
        var gapMinMS: Double?
        var gapMaxMS: Double?
        var durationMaxMS: Double = 0
        var inFlightMax: Double = 0
    }
    private var windows: [Kind: Window] = [:]
    private let explicitVerbose: Bool?
    var verbose: Bool { explicitVerbose ?? Self.verboseAtLaunch }
    let interval: TimeInterval

    static var verboseAtLaunch: Bool { DiagnosticConfiguration.current.debugEnabled() }

    init(verbose: Bool? = nil, interval: TimeInterval = DiagnosticConfiguration.current.summaryInterval) {
        precondition(interval > 0)
        self.explicitVerbose = verbose
        self.interval = interval
    }

    mutating func lines(_ message: String, kind: Kind?, at: TimeInterval,
                        sampleMS: Double? = nil, durationMS: Double? = nil, inFlight: Double? = nil) -> [String] {
        guard !verbose, let kind else { return [message] }
        guard var window = windows[kind] else {
            windows[kind] = Window(since: at, lastSampleMS: sampleMS)
            return [message]
        }
        window.count += 1
        if let sampleMS, let previous = window.lastSampleMS, sampleMS >= previous {
            let gap = sampleMS - previous
            window.gapMinMS = min(window.gapMinMS ?? gap, gap)
            window.gapMaxMS = max(window.gapMaxMS ?? gap, gap)
        }
        window.lastSampleMS = sampleMS
        window.durationMaxMS = max(window.durationMaxMS, durationMS ?? 0)
        window.inFlightMax = max(window.inFlightMax, inFlight ?? 0)
        if at - window.since >= interval {
            let gaps = window.gapMinMS.map { " gap_min_ms=\($0) gap_max_ms=\(window.gapMaxMS ?? $0)" } ?? ""
            let summary = "Routine log summary: kind=\(kind.rawValue) count=\(window.count) elapsed_ms=\(Int((at - window.since) * 1000))\(gaps) duration_max_ms=\(window.durationMaxMS) in_flight_max=\(window.inFlightMax) last={\(message.prefix(4096))}"
            windows[kind] = Window(since: at, lastSampleMS: sampleMS)
            return [summary]
        }
        windows[kind] = window
        return []
    }
}
