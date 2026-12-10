import Darwin
import Foundation
import Security

enum QuotaThreshold: Int, Codable, CaseIterable, Hashable {
    case thirty = 30, ten = 10, five = 5, empty = 0
}

struct QuotaAlertOptions: Equatable {
    var enabled = false
    var thresholds = Set(QuotaThreshold.allCases)
    var cycleReset = true
}

struct QuotaUsageWindowID: Codable, Hashable {
    let account: String
    let bucket: String
    let minutes: Int

    var isValid: Bool {
        (1...43_200).contains(minutes) && (1...64).contains(bucket.utf8.count) &&
            bucket.unicodeScalars.allSatisfy(Self.bucketCharacters.contains) && account.utf8.count == 64 &&
            account.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static let bucketCharacters = CharacterSet(charactersIn:
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_.")
}

struct QuotaUsageSample: Equatable {
    let window: QuotaUsageWindowID
    let observedAt: TimeInterval
    let resetAt: TimeInterval
    let percent: Int

    static let retention: TimeInterval = 30 * 86_400

    static func isResetTimeAdjustment(from previous: TimeInterval, to current: TimeInterval, minutes: Int) -> Bool {
        // Allow small clock corrections without merging adjacent short cycles.
        let tolerance = min(60, Double(minutes) * 60 / 4)
        return abs(current - previous) <= tolerance
    }

    static func samples(_ snapshot: QuotaSnapshot, account: String, now: TimeInterval) -> [Self] {
        guard snapshot.status == "ok", snapshot.fetched_at.isFinite, snapshot.fetched_at > 0,
              now >= snapshot.fetched_at, now - snapshot.fetched_at <= 90,
              account.utf8.count == 64,
              account.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return [] }
        let readings = snapshot.windows.compactMap { item -> Self? in
            guard let minutes = item.window_minutes,
                  let percent = item.remaining_percent, (0...100).contains(percent),
                  let reset = item.resetDate?.timeIntervalSince1970, reset > now,
                  reset - snapshot.fetched_at <= Double(minutes) * 60 + 60 else { return nil }
            let window = QuotaUsageWindowID(account: account, bucket: item.bucket, minutes: minutes)
            guard window.isValid else { return nil }
            return Self(window: window, observedAt: snapshot.fetched_at, resetAt: reset, percent: percent)
        }
        // An ambiguous duration within one bucket has no stable window identity.
        let counts = Dictionary(grouping: readings, by: \.window)
        return readings.filter { counts[$0.window]?.count == 1 }
    }

}

struct QuotaAlert: Equatable {
    enum Kind: Equatable { case threshold(QuotaThreshold), cycleReset }

    let window: QuotaUsageWindowID
    let percent: Int
    let kind: Kind
}

struct QuotaAlertLedger: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let window: QuotaUsageWindowID
        var resetAt: TimeInterval
        var observedAt: TimeInterval
        var percent: Int
        var crossed: Set<QuotaThreshold> = []
    }

    private(set) var entries: [Entry] = []

    var isValid: Bool {
        entries.count <= 256 && Set(entries.map(\.window)).count == entries.count && entries.allSatisfy {
            $0.window.isValid && $0.observedAt.isFinite && $0.resetAt.isFinite && $0.observedAt > 0 &&
                $0.observedAt < $0.resetAt && (0...100).contains($0.percent)
        }
    }

    mutating func add(_ sample: QuotaUsageSample, options: QuotaAlertOptions, establishesBaseline: Bool = false) -> QuotaAlert? {
        guard options.enabled else { return nil }
        entries.removeAll { $0.resetAt < sample.observedAt - QuotaUsageSample.retention }
        guard let index = entries.firstIndex(where: { $0.window == sample.window }) else {
            if entries.count >= 256, let oldest = entries.indices.min(by: { entries[$0].resetAt < entries[$1].resetAt }) {
                entries.remove(at: oldest)
            }
            entries.append(Entry(window: sample.window, resetAt: sample.resetAt, observedAt: sample.observedAt, percent: sample.percent))
            return nil
        }
        let prior = entries[index]
        guard sample.observedAt > prior.observedAt else { return nil }
        let shift = sample.resetAt - prior.resetAt
        if !QuotaUsageSample.isResetTimeAdjustment(from: prior.resetAt, to: sample.resetAt, minutes: sample.window.minutes) {
            guard shift > 0 else { return nil }
            // A future-date correction alone cannot establish a new cycle.
            let expired = sample.observedAt >= prior.resetAt
            let earlyReset = sample.percent == 100 && prior.percent < 100 && shift > 60
            guard expired || earlyReset || establishesBaseline else { return nil }
            entries[index] = Entry(window: sample.window, resetAt: sample.resetAt,
                                   observedAt: sample.observedAt, percent: sample.percent)
            if options.cycleReset && !establishesBaseline {
                return QuotaAlert(window: sample.window, percent: sample.percent, kind: .cycleReset)
            }
            return nil
        }
        guard establishesBaseline || sample.percent != prior.percent || shift != 0 else { return nil }
        entries[index].resetAt = sample.resetAt
        entries[index].percent = sample.percent
        entries[index].observedAt = sample.observedAt
        guard !establishesBaseline else { return nil }
        let crossed = options.thresholds.subtracting(prior.crossed).filter {
            prior.percent > $0.rawValue && sample.percent <= $0.rawValue
        }
        guard let threshold = crossed.min(by: { $0.rawValue < $1.rawValue }) else { return nil }
        entries[index].crossed.formUnion(crossed)
        return QuotaAlert(window: sample.window, percent: sample.percent, kind: .threshold(threshold))
    }
}

// Local storage for usage options. Files are private and bounded, and writes
// replace the old contents atomically before a notification can be delivered.
struct QuotaUsageFiles {
    static let standard = Self(directory: QuotaAppearance.url.deletingLastPathComponent().appendingPathComponent("Usage", isDirectory: true))
    private static let identityLock = NSLock()
    let directory: URL

    func identitySalt() throws -> String {
        Self.identityLock.lock()
        defer { Self.identityLock.unlock() }
        var bytes = [UInt8](repeating: 0, count: 32)
        let file = directory.appendingPathComponent("identity.key")
        if let saved = try read(file, limit: 32) {
            guard saved.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
            bytes = Array(saved)
        } else {
            let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            guard status == errSecSuccess else { throw CocoaError(.fileWriteUnknown) }
            try write(Data(bytes), to: file)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func read(_ file: URL, limit: Int) throws -> Data? {
        try ensurePrivateDirectory()
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0, (0...Int64(limit)).contains(info.st_size) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }

    func write(_ data: Data, to file: URL, commit: (_ replace: () throws -> Void) throws -> Void = { try $0() }) throws {
        try ensurePrivateDirectory()
        var stagingPath = Array(directory.appendingPathComponent(".usage-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&stagingPath)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let temporary = String(cString: stagingPath)
        defer { unlink(temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        try commit {
            guard rename(temporary, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    func remove(_ file: URL) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try ensurePrivateDirectory()
        guard unlink(file.path) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteNoPermission) }
    }

    private func ensurePrivateDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }
}
