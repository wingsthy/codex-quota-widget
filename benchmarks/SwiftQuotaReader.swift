import CoreFoundation
import CryptoKit
import Darwin
import Foundation

typealias JSON = [String: Any]

func jsonNumber(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
    return number.doubleValue
}

func writeJSON(_ value: JSON, to handle: FileHandle = .standardOutput) throws {
    var data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    data.append(10)
    try handle.write(contentsOf: data)
}

func decoded(_ data: Data) -> JSON? { (try? JSONSerialization.jsonObject(with: data)) as? JSON }

struct Lines {
    let descriptor: Int32
    private var buffer = Data()
    private(set) var ended = false

    init(_ descriptor: Int32) { self.descriptor = descriptor }

    mutating func receive() throws -> [JSON] {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let size = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if size < 0 && (errno == EINTR || errno == EAGAIN) { return [] }
        guard size >= 0 else { throw ReaderFault.connection }
        if size == 0 { ended = true; return [] }
        buffer.append(contentsOf: chunk.prefix(size))
        guard buffer.count <= 2_000_000 else { throw ReaderFault.invalid }
        var records: [JSON] = []
        while let newline = buffer.firstIndex(of: 10) {
            if let row = decoded(Data(buffer[..<newline])) { records.append(row) }
            buffer.removeSubrange(...newline)
        }
        return records
    }
}

private enum ReaderFault: String, Error {
    case connection = "Codex 连接失败"
    case closed = "Codex 已停止响应"
    case launch = "无法启动 Codex CLI"
    case noWindows = "额度数据不可用"
    case invalid = "额度响应格式异常"
    case login = "Codex 登录不可用"
    case rpc = "Codex 未返回额度数据"
    case timeout = "读取额度超时"
    case temporary = "Codex 额度接口暂时不可用"
    case rateLimited = "Codex 额度接口限流"

    var feedback: String {
        switch self {
        case .login: return "auth-unavailable"
        case .timeout: return "timeout"
        case .rateLimited: return "rate-limited"
        default: return "rpc-error"
        }
    }
}

private struct LoginVersion: Equatable {
    let device: Int32
    let file: UInt64
    let size: Int64
    let modification: Int
    let modificationNanos: Int
    let change: Int
    let changeNanos: Int

    init?(_ home: URL) {
        var info = stat()
        guard stat(home.appendingPathComponent("auth.json").path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        file = info.st_ino
        size = info.st_size
        modification = info.st_mtimespec.tv_sec
        modificationNanos = info.st_mtimespec.tv_nsec
        change = info.st_ctimespec.tv_sec
        changeNanos = info.st_ctimespec.tv_nsec
    }
}

private final class LoginFileWake {
    let descriptor: Int32
    private let file: URL
    private var watched: [Int32] = []

    init?(_ home: URL) {
        let descriptor = kqueue()
        guard descriptor >= 0 else { return nil }
        self.descriptor = descriptor
        file = home.appendingPathComponent("auth.json")
        rearm()
    }

    func rearm() {
        let previous = watched
        watched.removeAll()
        defer { previous.forEach { Darwin.close($0) } }
        let identityNotes = UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)
        let fileNotes = identityNotes | UInt32(NOTE_WRITE | NOTE_ATTRIB)

        // Replacing a link leaves its original target intact. Watch the
        // links along the configured path separately from the resolved file.
        var path = file
        while !path.path.isEmpty && path.path != "/" {
            watch(path, mode: S_IFLNK, notes: identityNotes, flags: O_SYMLINK)
            path = path.deletingLastPathComponent()
        }
        let watchingFile = watch(file, mode: S_IFREG, notes: fileNotes)
        // Unrelated directory writes only matter while waiting for auth.json.
        watch(file.deletingLastPathComponent(), mode: S_IFDIR, notes: watchingFile ? identityNotes : fileNotes)
    }

    @discardableResult
    private func watch(_ url: URL, mode: mode_t, notes: UInt32, flags: Int32 = 0) -> Bool {
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC | O_NONBLOCK | flags)
        guard fd >= 0 else { return false }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == mode else {
            Darwin.close(fd)
            return false
        }
        var event = kevent(ident: UInt(fd), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                           fflags: notes, data: 0, udata: nil)
        guard kevent(descriptor, &event, 1, nil, 0, nil) == 0 else {
            Darwin.close(fd)
            return false
        }
        watched.append(fd)
        return true
    }

    deinit {
        watched.forEach { Darwin.close($0) }
        Darwin.close(descriptor)
    }
}

private final class Server {
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    let identityEnabled: Bool
    var lines: Lines

    init(_ executable: URL, identityEnabled: Bool) throws {
        self.identityEnabled = identityEnabled
        lines = Lines(output.fileHandleForReading.fileDescriptor)
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func send(_ row: JSON) throws {
        do { try writeJSON(row, to: input.fileHandleForWriting) }
        catch { throw ReaderFault.connection }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        guard process.isRunning else { return }
        process.terminate()
        let limit = ProcessInfo.processInfo.systemUptime + 0.5
        while process.isRunning && ProcessInfo.processInfo.systemUptime < limit { Thread.sleep(forTimeInterval: 0.008) }
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
    }
}

private final class Reader {
    private struct AccountScope: Equatable {
        let salt: String
        let generation: Int
        let routing: Int
        let login: LoginVersion?
    }

    private enum Kind { case initialize, quota, proof }

    private struct Request {
        let id: Int
        let kind: Kind
        let start: Double
        let deadline: Double
        let generation: Int
        let login: LoginVersion?
        let scope: AccountScope?
        let key: String?
    }

    let executable: URL
    let home: URL
    let desktopSource: Bool
    let foreground: Double
    let background: Double
    let timeout: Double
    let manualCooldown: Double
    let clientInfo: JSON = ["name": "codex_quota_widget", "title": "Codex Quota Widget", "version": "1.1.0"]

    private var server: Server?
    private var control = Lines(STDIN_FILENO)
    private var pending: Request?
    private var requestID = 1
    private var active = true
    private var nextRead = 0.0
    private var lastRequest: Double?
    private var lastSuccess: Double?
    private var lastSuccessLogin: LoginVersion?
    private var connectedLogin: LoginVersion?
    private var observedLogin: LoginVersion?
    private var generation = 0
    private var routing = 0
    private var loggedOut = false
    private var announcedLogin: Bool?
    private var accountReadAt: Double?
    private var latestActivity: Bool?
    private var refresh = false
    private var manually = false
    private var requestedManualID: String?
    private var activeManualID: String?
    private var retrying = false
    private var timeouts = 0
    private var rateLimits = 0
    private var salt: String?
    private var proof: (scope: AccountScope, key: String?)?
    private var stop = false

    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private var cadence: Double { active ? foreground : background }

    init(executable: URL, home: URL, desktopSource: Bool, policy: JSON) {
        self.executable = executable
        self.home = home
        self.desktopSource = desktopSource
        observedLogin = LoginVersion(home)
        foreground = jsonNumber(policy["interval"]) ?? 30
        background = jsonNumber(policy["background_interval"]) ?? 60
        timeout = jsonNumber(policy["timeout"]) ?? 4
        manualCooldown = jsonNumber(policy["manual_interval"]) ?? 5
    }

    func run() throws {
        defer { closeServer() }
        let loginWake = LoginFileWake(home)
        try observeLogin(LoginVersion(home))
        while !stop {
            if pending == nil {
                try applyControls()
                if let target = accountReadAt, !retrying { nextRead = target }
                if now >= nextRead { try request() }
            } else if let pending, now >= pending.deadline {
                if pending.kind == .proof { self.pending = nil }
                else { try fail(.timeout, during: pending) }
            }
            if stop { return }
            let deadline = pending?.deadline ?? nextRead
            var pollList = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)]
            if let server { pollList.append(pollfd(fd: server.lines.descriptor, events: Int16(POLLIN), revents: 0)) }
            let loginIndex = pollList.count
            if let loginWake { pollList.append(pollfd(fd: loginWake.descriptor, events: Int16(POLLIN), revents: 0)) }
            let waiting = Int32(min(Double(Int32.max), ceil(max(0, deadline - now) * 1000)))
            let result = poll(&pollList, nfds_t(pollList.count), waiting)
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { throw ReaderFault.connection }
            if pollList[0].revents != 0 {
                for line in try control.receive() { readControl(line) }
                if control.ended || stop { return }
            }
            if let loginWake, pollList[loginIndex].revents != 0 {
                loginWake.rearm()
                try observeLogin(LoginVersion(home))
            }
            if loginIndex > 1, pollList[1].revents != 0, let server {
                do {
                    let lines = try server.lines.receive()
                    // A later account update in the same read can invalidate
                    // an earlier quota reply before it reaches the display.
                    for line in lines where line["method"] as? String == "account/updated" {
                        try handleAccountUpdate(line)
                    }
                    for line in lines where self.server === server && line["method"] as? String != "account/updated" {
                        try handleResponse(line)
                    }
                    if server.lines.ended, self.server === server { try fail(.closed, during: pending) }
                } catch let error as ReaderFault { try fail(error, during: pending) }
            }
        }
    }

    private func readControl(_ row: JSON) {
        stop = stop || row["stop"] as? Bool == true
        if let activity = row["active"] as? Bool { latestActivity = activity }
        if row["usage_salt"] != nil {
            salt = (row["usage_salt"] as? String).flatMap { Self.keyBytes($0) == nil ? nil : $0 }
        }
        if row["refresh"] as? Bool == true {
            refresh = true
            if row["manual"] as? Bool != false {
                manually = true
                if let id = row["manual_id"] as? String, id.utf8.count == 36 { requestedManualID = id }
            }
        }
    }

    private func applyControls() throws {
        let age = lastSuccess.map { now - $0 } ?? .infinity
        let earliestRefresh = lastRequest.map { $0 + manualCooldown } ?? 0
        if let activity = latestActivity, activity != active {
            active = activity
            if retrying, !active, let lastRequest { nextRead = max(nextRead, lastRequest + background) }
            if !retrying {
                if active && age >= foreground { nextRead = earliestRefresh }
                else if let lastRequest { nextRead = lastRequest + cadence }
            }
        }
        latestActivity = nil
        let cooldown = now < earliestRefresh
        if manually {
            if !retrying, !cooldown { nextRead = earliestRefresh; activeManualID = requestedManualID }
            else if let id = requestedManualID { try feedback(id, retrying ? "deferred" : "cooldown") }
        } else if refresh, !retrying, active, age >= foreground { nextRead = earliestRefresh }
        refresh = false
        manually = false
        requestedManualID = nil
    }

    private func request() throws {
        do {
            if let server, salt != nil, !server.identityEnabled { closeServer() }
            let login = LoginVersion(home)
            try observeLogin(login)
            if server != nil, login != connectedLogin {
                closeServer()
            }
            guard let server else {
                guard let connection = try openServer() else { return }
                self.server = connection
                var params: JSON = ["clientInfo": clientInfo]
                if salt != nil { params["capabilities"] = ["experimentalApi": true] }
                try dispatch(.initialize, method: "initialize", params: params, login: login)
                return
            }
            accountReadAt = nil
            let scope = salt.map { AccountScope(salt: $0, generation: generation, routing: routing, login: login) }
            lastRequest = now
            nextRead = now + cadence
            try dispatch(.quota, method: "account/rateLimits/read", params: ["excludeResetCreditDetails": true], login: login,
                         scope: server.identityEnabled ? scope : nil)
        } catch let error as ReaderFault { try fail(error, during: pending) }
    }

    private func openServer() throws -> Server? {
        let started = now
        let path = executable.path
        var before = stat()
        let hasDesktopStamp = desktopSource && fstatat(AT_FDCWD, path, &before, 0) == 0
        do {
            return try Server(executable, identityEnabled: salt != nil)
        } catch {
            let launchError = error as NSError
            let posixError = launchError.domain == NSPOSIXErrorDomain
                ? launchError : launchError.userInfo[NSUnderlyingErrorKey] as? NSError
            let badExecutableCodes: [Int32] = [ENOENT, ENOEXEC, EACCES, EPERM, EBADEXEC, EBADARCH, ESHLIBVERS, EBADMACHO]
            var current = stat()
            var failure: JSON = ["status": "unavailable", "stage": "initialize", "retain_previous": false]
            if fstatat(AT_FDCWD, path, &current, 0) != 0 || current.st_mode & S_IFMT != S_IFREG || access(path, X_OK) != 0 {
                failure["message"] = "找不到 Codex CLI"
                if desktopSource, active, !retrying, let lastRequest {
                    failure["desktop_retry_in_seconds"] = max(0, lastRequest + manualCooldown - now)
                }
            } else if hasDesktopStamp, let posixError, posixError.domain == NSPOSIXErrorDomain,
                      badExecutableCodes.contains(where: { Int($0) == posixError.code }) {
                failure["message"] = ReaderFault.launch.rawValue
                failure["failed_executable"] = ["device": before.st_dev, "inode": before.st_ino,
                                                "change_seconds": before.st_ctimespec.tv_sec,
                                                "change_nanoseconds": before.st_ctimespec.tv_nsec]
            } else {
                try fail(.launch, during: nil, initializationStarted: started)
                return nil
            }
            // The application verifies a replacement CLI before starting another reader.
            try writeJSON(failure)
            stop = true
            return nil
        }
    }

    private func dispatch(_ kind: Kind, method: String, params: JSON, login: LoginVersion?, scope: AccountScope? = nil) throws {
        let id = kind == .initialize ? 0 : requestID
        if kind != .initialize { requestID += 1 }
        let start = now
        pending = Request(id: id, kind: kind, start: start, deadline: start + (kind == .proof ? 0.5 : timeout),
                          generation: generation, login: login, scope: scope, key: scope != nil && proof?.scope == scope ? proof?.key : nil)
        try server?.send(["method": method, "id": id, "params": params])
    }

    private func handleAccountUpdate(_ row: JSON) throws {
        guard let params = row["params"] as? JSON, let mode = params["authMode"], mode is String || mode is NSNull else { return }
        if mode is String && params["reason"] as? String == "workspaceRoutingReady" {
            routing += 1
            return
        }
        generation += 1
        proof = nil
        loggedOut = mode is NSNull
        connectedLogin = LoginVersion(home)
        observedLogin = connectedLogin
        try invalidate(loggedOut: loggedOut)
        accountReadAt = loggedOut ? nil : nextAccountRead()
    }

    private func handleResponse(_ row: JSON) throws {
        guard let request = pending, row["id"] as? Int == request.id, now < request.deadline else { return }
        pending = nil
        let login = LoginVersion(home)
        try observeLogin(login)
        if request.kind == .proof {
            if request.generation == generation, request.login == login, let scope = request.scope,
               scope.salt == salt, let result = row["result"] as? JSON, !loggedOut {
                let verified = AccountScope(salt: scope.salt, generation: generation, routing: routing, login: login)
                proof = (verified, Self.accountKey(result, salt: scope.salt))
            }
            return
        }
        if request.kind == .quota && (request.generation != generation || request.login != login) {
            if rateLimits > 0 { nextRead = request.start + retryDelay }
            if accountReadAt == nil { try finishManual(announcedLogin == true ? "auth-unavailable" : "deferred") }
            return
        }
        if let failure = row["error"] as? JSON { try fail(Self.classify(failure), during: request); return }
        guard let result = row["result"] as? JSON else { try fail(.rpc, during: request); return }
        if request.kind == .initialize {
            connectedLogin = request.login
            try server?.send(["method": "initialized", "params": [:] as JSON])
            return
        }
        guard !loggedOut else { try fail(.login, during: request); return }
        guard var snapshot = Self.normalize(result) else { try fail(.noWindows, during: request); return }
        retrying = false
        timeouts = 0
        rateLimits = 0
        lastSuccess = now
        lastSuccessLogin = login
        announcedLogin = nil
        if request.scope != nil { snapshot["usage_request_id"] = request.id }
        try writeJSON(snapshot)
        try finishManual("ok")
        if let scope = request.scope, salt == scope.salt {
            let sameRouting = scope.routing == routing
            let key = sameRouting ? request.key : nil
            try writeJSON(["type": "quota_usage_identity", "request_id": request.id, "account_key": key as Any? ?? NSNull()])
            let currentScope = AccountScope(salt: scope.salt, generation: generation, routing: routing, login: login)
            if proof?.scope != currentScope {
                proof = (currentScope, nil)
                try dispatch(.proof, method: "account/read", params: ["refreshToken": false], login: login, scope: currentScope)
            }
        }
    }

    private func observeLogin(_ login: LoginVersion?) throws {
        guard login != observedLogin else { return }
        observedLogin = login
        guard login != nil || announcedLogin != true else { return }
        generation += 1
        proof = nil
        // File metadata can invalidate old quota, but only the CLI confirms
        // logout when credentials may be stored in the Keychain.
        try invalidate(loggedOut: false)
        accountReadAt = nextAccountRead()
    }

    private func nextAccountRead() -> Double {
        max(now + 0.2, (lastRequest ?? 0) + manualCooldown)
    }

    private func invalidate(loggedOut: Bool) throws {
        lastSuccess = nil
        lastSuccessLogin = nil
        if announcedLogin != loggedOut {
            announcedLogin = loggedOut
            try writeJSON(["type": "quota_account_changed", "logged_out": loggedOut])
        }
    }

    private func fail(_ issue: ReaderFault, during request: Request?, initializationStarted: Double? = nil) throws {
        pending = nil
        let obsolete = request?.kind == .quota && request?.generation != generation
        let sameLogin = lastSuccessLogin != nil && lastSuccessLogin == request?.login && lastSuccessLogin == LoginVersion(home)
        let canKeep = request?.kind == .quota && !obsolete && sameLogin && [.timeout, .temporary, .rateLimited].contains(issue)
        if !canKeep { lastSuccessLogin = nil }
        closeServer()
        timeouts = issue == .timeout ? timeouts + 1 : 0
        if issue == .rateLimited { rateLimits += 1 }
        nextRead = max(now, (initializationStarted ?? request?.start ?? lastRequest ?? now) + retryDelay)
        retrying = true
        if !obsolete {
            let stage = initializationStarted != nil || request?.kind == .initialize
                ? "initialize" : (request?.kind == .quota ? "read" : "idle")
            try writeJSON(["status": "unavailable", "message": issue.rawValue, "retain_previous": canKeep,
                           "stage": stage, "retry_in_seconds": max(0, nextRead - now)])
        }
        try finishManual(obsolete ? "deferred" : issue.feedback)
    }

    private var retryDelay: Double {
        let timeoutSteps = min(max(0, timeouts - 1), 4)
        let timeoutDelay = min(300, cadence * Double(1 << timeoutSteps))
        guard rateLimits > 0 else { return max(cadence, timeoutDelay) }
        let rateBase = max(cadence, background)
        let rateDelay = min(300, rateBase * Double(1 << min(rateLimits - 1, 4)))
        return max(rateBase, rateDelay, timeoutDelay)
    }

    private func closeServer() {
        server?.close()
        server = nil
        proof = nil
        connectedLogin = nil
        loggedOut = false
    }

    private func finishManual(_ outcome: String) throws {
        if let id = activeManualID { try feedback(id, outcome); activeManualID = nil }
    }

    private func feedback(_ id: String, _ outcome: String) throws {
        try writeJSON(["type": "quota_refresh_feedback", "id": id, "outcome": outcome])
    }

    private static func classify(_ error: JSON) -> ReaderFault {
        guard let message = error["message"] as? String else { return .rpc }
        if ["codex account authentication required to read rate limits", "chatgpt authentication required to read rate limits"].contains(message) { return .login }
        guard error["code"] as? Int == -32603, message.hasPrefix("failed to fetch codex rate limits: ") else { return .rpc }
        let pattern = /GET https?:\/\/[^\s]+ failed: ([1-5][0-9]{2})(?: |;)/
        if let code = message.firstMatch(of: pattern).map({ String($0.1) }) {
            switch code {
            case "401", "403": return .login
            case "429": return .rateLimited
            case "408", "500", "502", "503", "504": return .temporary
            default: return .rpc
            }
        }
        return message.contains("error sending request for url (https") ? .temporary : .rpc
    }

    private static func normalize(_ result: JSON) -> JSON? {
        let legacy = result["rateLimits"] as? JSON
        let supplied = result["rateLimitsByLimitId"] as? JSON
        let buckets = supplied.flatMap { $0.isEmpty ? nil : $0 } ?? legacy.map { [($0["limitId"] as? String ?? "codex"): $0] } ?? [:]
        let ordered = buckets.keys.sorted { left, right in
            if left == "codex" { return right != "codex" }
            if right == "codex" { return false }
            return left < right
        }
        var windows: [JSON] = []
        for name in ordered {
            guard let item = buckets[name] as? JSON else { continue }
            for key in ["primary", "secondary"] {
                guard let window = item[key] as? JSON else { continue }
                let used = jsonNumber(window["usedPercent"]).map { floor(max(0, min(100, 100 - $0))) }
                let duration = jsonNumber(window["windowDurationMins"]).flatMap { $0 > 0 ? Int(exactly: floor($0)) : nil }
                let reset = jsonNumber(window["resetsAt"]).flatMap { $0 > 0 ? Int(exactly: floor($0)) : nil }
                let label = (item["limitName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                windows.append(["bucket": name, "label": label as Any? ?? NSNull(), "remaining_percent": used as Any? ?? NSNull(),
                                "window_minutes": duration as Any? ?? NSNull(), "resets_at": reset as Any? ?? NSNull()])
            }
        }
        guard !windows.isEmpty else { return nil }
        var reading: JSON = ["status": "ok", "fetched_at": Int(Date().timeIntervalSince1970), "windows": windows]
        for item in [buckets["codex"] as? JSON, legacy] {
            if let plan = item?["planType"] as? String, plan.wholeMatch(of: /[A-Za-z0-9_-]{1,32}/) != nil {
                reading["plan_type"] = plan
                break
            }
        }
        if let raw = (result["rateLimitResetCredits"] as? JSON)?["availableCount"], jsonNumber(raw) != nil,
           let count = raw as? Int, count >= 0 { reading["reset_credits_available"] = count }
        return reading
    }

    private static func keyBytes(_ salt: String) -> Data? {
        guard salt.wholeMatch(of: /[a-f0-9]{64}/) != nil else { return nil }
        let bytes = Array(salt.utf8)
        return Data(stride(from: 0, to: bytes.count, by: 2).compactMap { start in
            UInt8(String(decoding: bytes[start..<(start + 2)], as: UTF8.self), radix: 16)
        })
    }

    private static func accountKey(_ result: JSON, salt: String) -> String? {
        let allowed = /[A-Za-z0-9._:-]{1,128}/
        guard (result["account"] as? JSON)?["type"] as? String == "chatgpt",
              let user = result["userId"] as? String, user.wholeMatch(of: allowed) != nil,
              let workspace = (result["workspaceRouting"] as? JSON)?["chatgptAccountId"] as? String,
              workspace.wholeMatch(of: allowed) != nil, let secret = keyBytes(salt) else { return nil }
        let message = Data("codex-quota-usage-v1\0\(user)\0\(workspace)".utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret)).map { String(format: "%02x", $0) }.joined()
    }
}

@main
enum SwiftQuotaReader {
    static func main() throws {
        switch CommandLine.arguments.dropFirst().first {
        case "--watch-fixture":
            let env = ProcessInfo.processInfo.environment
            guard env["QUOTA_BENCH_SCENARIO"] != nil,
                  let home = env["CODEX_HOME"].map({ URL(fileURLWithPath: $0) }),
                  let executable = env["CODEX_QUOTA_CODEX"].map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath() }),
                  home.resolvingSymlinksInPath().deletingLastPathComponent() == executable.deletingLastPathComponent(),
                  let data = env["QUOTA_BENCH_POLICY"]?.data(using: .utf8), let policy = decoded(data) else {
                throw ReaderFault.launch
            }
            signal(SIGPIPE, SIG_IGN)
            try Reader(executable: executable, home: home, desktopSource: env["CODEX_QUOTA_SOURCE"] == "desktop", policy: policy).run()
        case "--export-fixture":
            try SwiftQuotaExport.run()
        default:
            throw ReaderFault.invalid
        }
    }
}
