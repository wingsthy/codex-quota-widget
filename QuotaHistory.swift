import Foundation

struct QuotaTrend: Equatable {
    struct Point: Equatable, Identifiable {
        let date: Date
        let percent: Int
        let segment: Int
        var id: Date { date }
    }

    struct Prediction: Equatable {
        let remainingSeconds: TimeInterval
        let earlyBy: TimeInterval
    }

    let points: [Point]
    let observedToday: Int?
    let usedThisCycle: Int
    let resetsAt: Date
    let prediction: Prediction?
}

struct QuotaHistoryDisplayKey: Hashable {
    let bucket: String
    let minutes: Int
    let reset: TimeInterval

    init(_ sample: QuotaUsageSample) {
        bucket = sample.window.bucket
        minutes = sample.window.minutes
        reset = sample.resetAt
    }

    init?(_ window: QuotaWindow) {
        guard let minutes = window.window_minutes, let reset = window.resetDate else { return nil }
        self.bucket = window.bucket
        self.minutes = minutes
        self.reset = reset.timeIntervalSince1970
    }
}

struct QuotaHistoryLedger: Codable, Equatable {
    struct Span: Codable, Equatable {
        var first: TimeInterval
        var last: TimeInterval
        let percent: Int
        var continues: Bool
    }

    struct Cycle: Codable, Equatable {
        let window: QuotaUsageWindowID
        var reset: TimeInterval
        var spans: [Span]
    }

    private(set) var cycles: [Cycle] = []
    private static let maximumGap: TimeInterval = 150
    private static let maximumSpans = 6_000

    var isValid: Bool {
        guard cycles.count <= 64, cycles.reduce(0, { $0 + $1.spans.count }) <= Self.maximumSpans else { return false }
        return cycles.allSatisfy { cycle in
            guard cycle.window.isValid, cycle.reset.isFinite, cycle.spans.first?.continues == false else { return false }
            let ordered = zip(cycle.spans, cycle.spans.dropFirst()).allSatisfy { pair in
                let gap = pair.1.first - pair.0.last
                return gap > 0 && (!pair.1.continues || gap <= Self.maximumGap)
            }
            return ordered && cycle.spans.allSatisfy {
                $0.first.isFinite && $0.first > 0 && $0.last.isFinite && $0.first <= $0.last &&
                    $0.last < cycle.reset && (0...100).contains($0.percent)
            }
        }
    }

    /// Unchanged readings extend an observed span. Persist only changes,
    /// discontinuities and periodic evidence of continued observation.
    mutating func add(_ sample: QuotaUsageSample, forceGap: Bool = false) -> Bool {
        let pruned = prune(at: sample.observedAt)
        let index: Int
        if let existing = cycles.firstIndex(where: { $0.window == sample.window && $0.reset == sample.resetAt }) {
            index = existing
        } else {
            let latest = cycles.indices.filter { cycles[$0].window == sample.window }
                .max { cycles[$0].reset < cycles[$1].reset }
            if let latest, QuotaUsageSample.isResetTimeAdjustment(from: cycles[latest].reset, to: sample.resetAt,
                                                                  minutes: sample.window.minutes) {
                index = latest
            } else {
                if let latest, cycles[latest].reset > sample.resetAt { return pruned }
                cycles.append(Cycle(window: sample.window, reset: sample.resetAt, spans: []))
                index = cycles.count - 1
            }
        }
        let last = cycles[index].spans.last
        if let last, sample.observedAt <= last.last { return pruned }
        let adjustedReset = cycles[index].reset != sample.resetAt
        cycles[index].reset = sample.resetAt
        let continuous = !forceGap && last.map { sample.observedAt - $0.last <= Self.maximumGap } == true
        if let last, continuous, sample.percent == last.percent {
            cycles[index].spans[cycles[index].spans.count - 1].last = sample.observedAt
            return pruned || adjustedReset || floor(last.last / 600) != floor(sample.observedAt / 600)
        }
        cycles[index].spans.append(Span(first: sample.observedAt, last: sample.observedAt,
                                        percent: sample.percent, continues: continuous))
        limitSize()
        return true
    }

    @discardableResult
    mutating func prune(at time: TimeInterval) -> Bool {
        let boundary = time - QuotaUsageSample.retention
        var changed = false
        for index in cycles.indices {
            let spans = cycles[index].spans
            guard let discarded = spans.first, discarded.first < boundary else { continue }
            changed = true
            cycles[index].spans.removeAll { $0.last < boundary }
            if !cycles[index].spans.isEmpty {
                cycles[index].spans[0].first = max(cycles[index].spans[0].first, boundary)
                cycles[index].spans[0].continues = false
            }
        }
        if changed { cycles.removeAll { $0.spans.isEmpty } }
        return changed
    }

    func trend(for sample: QuotaUsageSample, calendar: Calendar = .current) -> QuotaTrend? {
        guard let cycle = cycles.first(where: { $0.window == sample.window && $0.reset == sample.resetAt }),
              let latest = cycle.spans.last, latest.last == sample.observedAt,
              latest.percent == sample.percent else { return nil }
        let now = Date(timeIntervalSince1970: sample.observedAt)
        let startOfDay = calendar.startOfDay(for: now).timeIntervalSince1970
        let reset = Date(timeIntervalSince1970: cycle.reset)
        var segment = -1
        var points: [QuotaTrend.Point] = []
        var today: Int?
        for (index, span) in cycle.spans.enumerated() {
            if !span.continues { segment += 1 }
            points.append(.init(date: Date(timeIntervalSince1970: span.first), percent: span.percent, segment: segment))
            if span.first < span.last {
                points.append(.init(date: Date(timeIntervalSince1970: span.last), percent: span.percent, segment: segment))
                if span.last > startOfDay, span.last - max(span.first, startOfDay) >= 30 {
                    today = today ?? 0
                }
            }
            if index > 0, span.continues, cycle.spans[index - 1].last >= startOfDay {
                today = (today ?? 0) + max(0, cycle.spans[index - 1].percent - span.percent)
            }
        }
        return QuotaTrend(points: points, observedToday: today, usedThisCycle: 100 - sample.percent, resetsAt: reset,
                          prediction: prediction(cycle: cycle, sample: sample, dayStart: startOfDay, calendar: calendar))
    }

    private func prediction(cycle: Cycle, sample: QuotaUsageSample, dayStart: TimeInterval,
                            calendar: Calendar) -> QuotaTrend.Prediction? {
        guard sample.window.minutes == 10_080, sample.percent > 0 else { return nil }
        let cycleStart = cycle.reset - Double(sample.window.minutes) * 60
        var observedDays = 0
        var consumption = 0
        var observedDuration = 0.0
        var dayEnd = Date(timeIntervalSince1970: dayStart)
        while observedDays < 3, let day = calendar.date(byAdding: .day, value: -1, to: dayEnd),
              day.timeIntervalSince1970 >= cycleStart {
            if let start = boundaryPercent(day.timeIntervalSince1970, in: cycle.spans),
               let finish = boundaryPercent(dayEnd.timeIntervalSince1970, in: cycle.spans), start >= finish,
               hasCoverage(day, until: dayEnd, spans: cycle.spans, calendar: calendar) {
                consumption += start - finish
                observedDuration += dayEnd.timeIntervalSince(day)
                observedDays += 1
            }
            dayEnd = day
        }
        guard observedDays == 3, consumption > 0 else { return nil }
        let recent = cycle.spans.filter { $0.last >= dayEnd.timeIntervalSince1970 }
        guard zip(recent, recent.dropFirst()).allSatisfy({ pair in pair.0.percent >= pair.1.percent }) else { return nil }
        let seconds = Double(sample.percent) * observedDuration / Double(consumption)
        return .init(remainingSeconds: seconds, earlyBy: max(0, sample.resetAt - sample.observedAt - seconds))
    }

    private func boundaryPercent(_ time: TimeInterval, in spans: [Span]) -> Int? {
        guard let index = spans.lastIndex(where: { $0.first <= time }) else { return nil }
        if spans[index].last >= time { return spans[index].percent }
        let next = index + 1
        guard next < spans.count, spans[next].continues,
              spans[next].first - spans[index].last <= Self.maximumGap else { return nil }
        // Attribute changes to the observation time. Use a boundary only
        // when verified samples bracket it without an observation gap.
        return spans[index].percent
    }

    private func hasCoverage(_ start: Date, until end: Date, spans: [Span], calendar: Calendar) -> Bool {
        var startOfHour = start
        var hours = 0
        while startOfHour < end, let endOfHour = calendar.date(byAdding: .hour, value: 1, to: startOfHour) {
            let lower = startOfHour.timeIntervalSince1970
            let upper = min(endOfHour, end).timeIntervalSince1970
            if spans.contains(where: { span in
                let containsFirst = span.first >= lower && span.first < upper
                let containsLast = span.last >= lower && span.last < upper
                return containsFirst || containsLast || (span.first < lower && span.last >= upper)
            }) { hours += 1 }
            if hours >= 12 { return true }
            startOfHour = endOfHour
        }
        return false
    }

    private mutating func limitSize() {
        if cycles.count > 64 {
            cycles.sort { $0.reset > $1.reset }
            cycles.removeLast(cycles.count - 64)
        }
        var total = cycles.reduce(0) { $0 + $1.spans.count }
        while total > Self.maximumSpans {
            guard let oldest = cycles.indices.min(by: { (cycles[$0].spans.first?.last ?? 0) < (cycles[$1].spans.first?.last ?? 0) }) else { return }
            cycles[oldest].spans.removeFirst()
            if cycles[oldest].spans.isEmpty { cycles.remove(at: oldest) }
            else { cycles[oldest].spans[0].continues = false }
            total -= 1
        }
    }
}

final class QuotaHistoryStore {
    private final class Observation {
        private let lock = NSLock()
        private var active = true

        var isActive: Bool { lock.withLock { active } }

        func invalidate() { lock.withLock { active = false } }

        func commit(_ replace: () throws -> Void) throws {
            try lock.withLock {
                guard active else { throw CancellationError() }
                try replace()
            }
        }
    }

    enum Status: Equatable {
        case off, preparing, waitingForAccount, waitingForRead, recording, unavailable, cleared

        func detail(in language: QuotaLanguage) -> String? {
            switch self {
            case .off: return nil
            case .preparing: return language.text("正在准备本地记录…", "Preparing local history…")
            case .waitingForAccount: return language.text("等待所选 CLI 确认用户和工作区。", "Waiting for the selected CLI to confirm the user and workspace.")
            case .waitingForRead: return language.text("等待有效额度读数。", "Waiting for a valid quota reading.")
            case .recording: return language.text("正在本机记录额度变化。", "Recording quota changes on this Mac.")
            case .unavailable: return language.text("暂时无法使用本地记录。", "Local history is unavailable.")
            case .cleared: return language.text("本地历史已清除。", "Local history cleared.")
            }
        }
    }

    private let files: QuotaUsageFiles
    private let queue: DispatchQueue
    private var ledger: QuotaHistoryLedger?  // Queue-owned.
    private var lastSampled: Set<QuotaUsageWindowID> = []  // Queue-owned.
    private var enabled = false
    private var stateGeneration = 0
    private var observation = Observation()
    private var lastMaintenance = -Double.infinity
    private(set) var status = Status.off {
        didSet { if oldValue != status { onStatus?(status) } }
    }

    var onStatus: ((Status) -> Void)?
    var onIdentitySalt: ((String?) -> Void)?
    var onTrends: ((Int, [QuotaHistoryDisplayKey: QuotaTrend]) -> Void)?

    init(files: QuotaUsageFiles = .standard,
         queue: DispatchQueue = DispatchQueue(label: "com.wingsthy.codex.quotaoverlay.usage-history", qos: .utility)) {
        self.files = files
        self.queue = queue
    }

    private var file: URL { files.directory.appendingPathComponent("history.json") }

    func configure(enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        stateGeneration += 1
        let token = stateGeneration
        invalidateObservation()
        if !enabled {
            onIdentitySalt?(nil)
            status = .off
            return
        }
        status = .preparing
        queue.async { [weak self] in
            guard let self else { return }
            let salt = try? self.files.identitySalt()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.enabled, self.stateGeneration == token else { return }
                self.onIdentitySalt?(salt)
                self.status = salt == nil ? .unavailable : .waitingForAccount
            }
        }
    }

    func maintain(at now: TimeInterval) {
        guard now >= lastMaintenance + 86_400 else { return }
        lastMaintenance = now
        queue.async { [weak self] in
            guard let self, FileManager.default.fileExists(atPath: self.file.path) else { return }
            guard var current = try? self.load(), current.prune(at: now) else { return }
            try? self.save(current)
        }
    }

    func invalidateObservation() {
        observation.invalidate()
        observation = Observation()
        if enabled { status = .waitingForAccount }
        queue.async { [weak self] in self?.lastSampled.removeAll() }
    }

    func accept(snapshot: QuotaSnapshot, account: String?, now: TimeInterval) {
        guard enabled, let id = snapshot.usage_request_id else { return }
        guard let account else { invalidateObservation(); return }
        let samples = QuotaUsageSample.samples(snapshot, account: account, now: now)
        let token = observation
        queue.async { [weak self] in
            guard let self, token.isActive else { return }
            let result = Result { try self.record(samples, now: now, observation: token) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.enabled, self.observation === token else { return }
                switch result {
                case .success(let trends):
                    self.status = samples.isEmpty ? .waitingForRead : .recording
                    self.onTrends?(id, trends)
                case .failure:
                    self.status = .unavailable
                    self.onTrends?(id, [:])
                }
            }
        }
    }

    func clear() {
        invalidateObservation()
        let token = observation
        queue.async { [weak self] in
            guard let self else { return }
            let result = Result { try self.files.remove(self.file) }
            if case .success = result { self.ledger = nil }
            DispatchQueue.main.async { [weak self] in
                guard let self, token === self.observation else { return }
                switch result {
                case .success: self.status = .cleared
                case .failure: self.status = .unavailable
                }
            }
        }
    }

    private func record(_ samples: [QuotaUsageSample], now: TimeInterval,
                        observation: Observation) throws -> [QuotaHistoryDisplayKey: QuotaTrend] {
        let previous = lastSampled
        // A failed load or save breaks continuity with the next observation.
        lastSampled.removeAll()
        var current = try load()
        var changed = current.prune(at: now)
        for sample in samples {
            if current.add(sample, forceGap: !previous.contains(sample.window)) { changed = true }
        }
        if changed { try save(current, observation: observation) }
        else { try observation.commit { ledger = current } }
        lastSampled = Set(samples.map(\.window))
        var trends: [QuotaHistoryDisplayKey: QuotaTrend] = [:]
        for sample in samples {
            trends[QuotaHistoryDisplayKey(sample)] = current.trend(for: sample)
        }
        return trends
    }

    private func load() throws -> QuotaHistoryLedger {
        if let ledger { return ledger }
        let bytes = try files.read(file, limit: 1_048_576)
        let saved = try bytes.map { try JSONDecoder().decode(QuotaHistoryLedger.self, from: $0) } ?? QuotaHistoryLedger()
        guard saved.isValid else { throw CocoaError(.fileReadCorruptFile) }
        return saved
    }

    private func save(_ state: QuotaHistoryLedger, observation: Observation? = nil) throws {
        let bytes = try JSONEncoder().encode(state)
        guard bytes.count <= 1_048_576 else { throw CocoaError(.fileWriteOutOfSpace) }
        try files.write(bytes, to: file) { replace in
            // Serialize only the final rename with cancellation. Encoding and
            // staging the file stay off the UI thread and outside the lock.
            if let observation { try observation.commit(replace) }
            else { try replace() }
        }
        ledger = state
    }
}
