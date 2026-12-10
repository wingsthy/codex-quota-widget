import Darwin
import Foundation

// Prototype only. The comparison generates the policy from the shipped
// exporter so that the two implementations are measured with the same rules.
enum SwiftQuotaExport {
    private struct Policy: Decodable {
        let states: [String: Set<String>]
        let events: Set<String>
        let numbers: Set<String>
        let recoveryNumbers: Set<String>
        let recoveryValues: [String: Set<String>]
        let maxRecords: Int
        let maxScanned: Int
        let maxLine: Int
        let eventLabels: [String: String]
        let stateLabels: [String: [String: String]]
        let detailLabels: [String: String]
        let language: String?
    }

    private struct AppInstance: Hashable { let boot: String; let pid: Int }

    private struct LogTimestamp {
        private static let monthLengths: [Int32] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        private var lastSecond: [UInt8] = []
        private var lastZone: [UInt8] = []
        private var lastWholeMicros: Int64?

        mutating func microseconds(_ text: String) -> Int64? {
            let bytes = Array(text.utf8)
            guard (22...32).contains(bytes.count), bytes[19] == 46 else { return nil }
            var zoneStart = 20
            var fraction: Int64 = 0
            while zoneStart < bytes.count, Self.isDigit(bytes[zoneStart]) {
                guard zoneStart < 26 else { return nil }
                fraction = fraction * 10 + Int64(bytes[zoneStart] - 48)
                zoneStart += 1
            }
            guard (21..<bytes.count).contains(zoneStart) else { return nil }
            let seconds = bytes[..<19]
            let zone = bytes[zoneStart...]
            if !lastSecond.elementsEqual(seconds) || !lastZone.elementsEqual(zone) {
                // Unified Logging emits many rows per second in the same time
                // zone. Validate and parse the calendar fields once per run.
                lastSecond = Array(seconds)
                lastZone = Array(zone)
                lastWholeMicros = wholeSecondMicros(seconds, zone: zone)
            }
            for _ in zoneStart..<26 { fraction *= 10 }
            return lastWholeMicros.map { $0 + fraction }
        }

        private func wholeSecondMicros(_ seconds: ArraySlice<UInt8>, zone: ArraySlice<UInt8>) -> Int64? {
            let separators: [Int: UInt8] = [4: 45, 7: 45, 10: 32, 13: 58, 16: 58]
            guard seconds.enumerated().allSatisfy({ index, byte in
                separators[index].map { byte == $0 } ?? Self.isDigit(byte)
            }), let offset = Self.zoneOffset(zone) else { return nil }
            let year = Self.decimal(seconds[0..<4])
            let month = Self.decimal(seconds[5..<7])
            let day = Self.decimal(seconds[8..<10])
            let hour = Self.decimal(seconds[11..<13])
            let minute = Self.decimal(seconds[14..<16])
            let second = Self.decimal(seconds[17..<19])
            guard year > 0, (1...12).contains(month), hour < 24, minute < 60, second < 60 else { return nil }
            let leapYear = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let monthLength = Self.monthLengths[Int(month - 1)] + (month == 2 && leapYear ? 1 : 0)
            guard (1...monthLength).contains(day) else { return nil }
            var calendar = tm()
            calendar.tm_year = year - 1900
            calendar.tm_mon = month - 1
            calendar.tm_mday = day
            calendar.tm_hour = hour
            calendar.tm_min = minute
            calendar.tm_sec = second
            return (Int64(timegm(&calendar)) - Int64(offset)) * 1_000_000
        }

        private static func zoneOffset(_ zone: ArraySlice<UInt8>) -> Int32? {
            if zone.elementsEqual([90]) { return 0 }
            let parts = Array(zone)
            guard [5, 6].contains(parts.count), parts[0] == 43 || parts[0] == 45,
                  parts.count == 5 || parts[3] == 58 else { return nil }
            let digits = parts.dropFirst().filter { $0 != 58 }
            guard digits.count == 4, digits.allSatisfy(isDigit) else { return nil }
            let hour = decimal(digits[0..<2]), minute = decimal(digits[2..<4])
            guard hour < 24, minute < 60 else { return nil }
            return (parts[0] == 45 ? -1 : 1) * (hour * 3600 + minute * 60)
        }

        private static func decimal(_ digits: ArraySlice<UInt8>) -> Int32 {
            digits.reduce(0) { $0 * 10 + Int32($1 - 48) }
        }

        private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
    }

    static func run() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 5, ["text", "json"].contains(arguments[3]),
              ["15m", "1h", "6h", "24h"].contains(arguments[4]) else { throw CocoaError(.fileReadCorruptFile) }
        let policy = try JSONDecoder().decode(Policy.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
        guard policy.maxRecords > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let includeTiming = arguments[3] == "text"
        var recent: [(event: JSON, identity: AppInstance?, timestamp: String?)] = []
        var oldest = 0
        var omitted = 0
        var count = 0
        var truncated = false
        while let line = readLine(strippingNewline: false) {
            if count >= policy.maxScanned { truncated = true; break }
            count += 1
            guard line.unicodeScalars.count <= policy.maxLine, let wrapper = decoded(Data(line.utf8)),
                  let result = sanitize(wrapper, policy: policy) else { omitted += 1; continue }
            var identity: AppInstance?
            var timestamp: String?
            if wrapper["eventMessage"] != nil {
                if let pid = wrapper["processID"] as? Int, jsonNumber(wrapper["processID"]) != nil, pid > 0,
                   let boot = wrapper["bootUUID"] as? String {
                    identity = AppInstance(boot: boot, pid: pid)
                }
                if includeTiming { timestamp = wrapper["timestamp"] as? String }
            }
            if recent.count < policy.maxRecords {
                recent.append((result, identity, timestamp))
            } else {
                recent[oldest] = (result, identity, timestamp)
                oldest = (oldest + 1) % policy.maxRecords
                truncated = true
            }
        }
        var timestamps = LogTimestamp()
        var origin: Int64?
        var instances: [AppInstance: Int] = [:]
        let records = (recent[oldest...] + recent[..<oldest]).map { item -> JSON in
            var event = item.event
            if let identity = item.identity {
                if instances[identity] == nil { instances[identity] = instances.count + 1 }
                event["instance"] = instances[identity]
            }
            if let timestamp = item.timestamp, let stamp = timestamps.microseconds(timestamp) {
                if origin == nil { origin = stamp }
                if let origin, stamp >= origin { event["offsetMicros"] = stamp - origin }
            }
            return event
        }
        if includeTiming {
            writeText(records, omitted: omitted, truncated: truncated, last: arguments[4], policy: policy)
        } else {
            try writeJSON(["format": "codex-quota-diagnostics-v1", "events": records, "omitted_records": omitted,
                           "truncated": truncated,
                           "note": "Allowlisted status/timing events only. Instance numbers are local to this export. No quota values, reset times, paths, PIDs, window geometry, credentials or raw debug text."])
        }
    }

    private static func sanitize(_ envelope: JSON, policy: Policy) -> JSON? {
        let value: JSON
        if envelope["eventMessage"] != nil {
            guard envelope["subsystem"] as? String == "com.wingsthy.codex.quotaoverlay",
                  let raw = envelope["eventMessage"] as? String, let parsed = decoded(Data(raw.utf8)) else { return nil }
            value = parsed
        } else { value = envelope }
        guard value["type"] as? String == "quota-overlay-event", let event = value["event"] as? String,
              policy.events.contains(event) else { return nil }
        var result: JSON = ["event": event]
        if let choices = policy.states[event] {
            guard let state = value["state"] as? String, choices.contains(state) else { return nil }
            result["state"] = state
        }
        let recovery = event == "placement-recovery"
        let numbers = recovery ? policy.numbers.union(policy.recoveryNumbers) : policy.numbers
        for key in numbers {
            let number = jsonNumber(value[key]) ?? (value[key] as? String).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if let number, number.isFinite, (0...1e12).contains(number) { result[key] = number }
        }
        var flags = ["ordered", "on_screen", "server_running"]
        if recovery {
            flags += ["editor", "fresh_anchor", "interrupted", "sidebar", "searching", "periodic", "menu_opened", "menu_closed"]
            for (key, allowed) in policy.recoveryValues {
                if let text = value[key] as? String, allowed.contains(text) { result[key] = text }
            }
        }
        for key in flags {
            if let flag = value[key] as? String, ["true", "false"].contains(flag) { result[key] = flag == "true" }
        }
        let choices = ["source_hint": ["no-stdout-reply", "stdout-without-reply", "unmatched-reply"],
                       "stage": ["read", "initialize", "idle"],
                       "kind": ["quotaStart", "quotaEnd", "quotaUnchanged", "placementAligned", "placementWork", "placementIdentity"]]
        for (key, allowed) in choices {
            if let text = value[key] as? String, allowed.contains(text) { result[key] = text }
        }
        return result
    }

    private static func relativeTime(_ micros: Int64) -> String {
        // At a half millisecond, match the reference formatter's rounding of
        // the floating-point second value. Use integer formatting for all
        // other timestamps to avoid calling Foundation's formatter per row.
        if micros % 1000 == 500 { return String(format: "+%.3fs", Double(micros) / 1_000_000) }
        let millis = (micros + 500) / 1000
        let digits = String(millis % 1000)
        let padding = String(repeating: "0", count: 3 - digits.count)
        return "+\(millis / 1000).\(padding)\(digits)s"
    }

    private static func writeText(_ items: [JSON], omitted: Int, truncated: Bool, last: String, policy: Policy) {
        let english = policy.language == "en"
        print(english ? "Codex Quota Overlay · Sanitized diagnostics" : "Codex 额度圆环 · 脱敏诊断")
        print(english ? "Last \(last)  |  Exported \(items.count)  |  Skipped \(omitted)" :
            "采集范围 最近 \(last)  ｜  已导出 \(items.count) 条  ｜  已跳过 \(omitted) 条")
        if truncated {
            print(english ? "The export reached its limit. Some records may be missing." : "已达到导出上限，记录可能不完整。")
        }
        print(english ? "Times are relative to the first timestamped record. Instance numbers apply only to this export.\n" :
            "时间为相对首条可计算记录的偏移。实例编号仅用于本次导出。\n")
        if items.isEmpty { print(english ? "No diagnostic events in this time range." : "这段时间内没有可导出的诊断事件。") }
        for item in items {
            guard let event = item["event"] as? String, var label = policy.eventLabels[event] else { continue }
            if let state = item["state"] as? String { label += " · " + (policy.stateLabels[event]?[state] ?? state) }
            if event == "presentation" {
                if item["on_screen"] as? Bool == true { label += english ? " · Visible" : " · 已显示" }
                else if item["ordered"] as? Bool == false { label += english ? " · Hidden" : " · 已隐藏" }
                else if item["on_screen"] as? Bool == false { label += english ? " · Temporarily not visible" : " · 暂不可见" }
            }
            let timing = (item["offsetMicros"] as? Int64).map(relativeTime) ?? (english ? "Time unknown" : "时间未知")
            let instance = (item["instance"] as? Int).map { english ? "Instance \($0)" : "实例 \($0)" }
                ?? (english ? "Instance unknown" : "实例未知")
            let details = item.keys.sorted().filter { !["event", "state", "instance", "offsetMicros"].contains($0) }.compactMap { key -> String? in
                guard let value = item[key] else { return nil }
                let text: String
                if let word = value as? String {
                    switch key {
                    case "outcome": text = policy.stateLabels["placement"]?[word] ?? word
                    case "anchor": text = policy.stateLabels["attachment"]?[word] ?? word
                    case "reason": text = policy.stateLabels["placement-reason"]?[word] ?? word
                    case "trigger": text = policy.stateLabels["trigger"]?[word] ?? word
                    default: text = word
                    }
                } else if let number = jsonNumber(value) {
                    text = Int(exactly: number).map(String.init) ?? String(number)
                } else if let flag = value as? Bool { text = english ? (flag ? "Yes" : "No") : (flag ? "是" : "否") }
                else { return nil }
                let unit = key.hasSuffix("_ms") ? " ms" : (key.hasSuffix("_s") ? " s" : "")
                return "\(policy.detailLabels[key] ?? key) \(text)\(unit)"
            }
            if !details.isEmpty { label += english ? "  |  " + details.joined(separator: ", ") : "  ｜  " + details.joined(separator: "，") }
            print("\(timing)  \(instance)  \(label)")
        }
    }
}
