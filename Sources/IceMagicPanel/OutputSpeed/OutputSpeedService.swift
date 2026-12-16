import Foundation
import CoreFoundation

enum OutputTransport: String {
    case webSocket = "WS"
    case stream = "流式"
    case synchronous = "同步"
    case cyber = "Cyber"
    case unknown = "未知"

    static func resolve(requestType: String?, stream: Bool?) -> Self {
        switch requestType {
        case "ws_v2": return .webSocket
        case "stream": return .stream
        case "sync": return .synchronous
        case "cyber": return .cyber
        case nil:
            guard let stream else { return .unknown }
            return stream ? .stream : .synchronous
        default: return .unknown
        }
    }
}

struct OutputSpeedSample: Equatable {
    let id: String
    let model: String
    let date: Date
    let outputTokens: Double
    let durationMilliseconds: Double
    var transport: OutputTransport = .unknown
    var tokensPerSecond: Double { outputTokens * 1000 / durationMilliseconds }
}

struct OutputSpeedSnapshot {
    let samples: [OutputSpeedSample]
    let checkedAt: Date
    let windowComplete: Bool

    func recentSamples(now: Date) -> [OutputSpeedSample] {
        samples.filter { $0.date >= now.addingTimeInterval(-300) && $0.date <= min(now, checkedAt) }
    }

    func latest(now: Date) -> OutputSpeedSample? {
        samples.filter { $0.date <= min(now, checkedAt) }.max { $0.date < $1.date }
    }

    func average(now: Date) -> Double? {
        guard windowComplete else { return nil }
        let recent = recentSamples(now: now)
        let duration = recent.reduce(0) { $0 + $1.durationMilliseconds }
        guard duration > 0 else { return nil }
        let result = recent.reduce(0) { $0 + $1.outputTokens } * 1000 / duration
        return result.isFinite ? result : nil
    }

    func averageTransport(now: Date) -> String? {
        guard average(now: now) != nil else { return nil }
        let types = Set(recentSamples(now: now).map { $0.transport.rawValue })
        return types.count == 1 ? types.first : "混合"
    }
}

struct OutputSpeedPage {
    let samples: [OutputSpeedSample]
    let itemCount: Int
    let total: Int
    let oldestDate: Date?
    let allDatesValid: Bool
}

enum OutputSpeedParser {
    // Website formula, verified 2026-10-16 in its output-tps renderer:
    // output_tokens * 1000 / duration_ms, including first-token wait.
    static func page(_ data: Data, keyID: String) throws -> OutputSpeedPage {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.schemaChanged
        }
        let payload = root["data"] as? [String: Any] ?? root
        guard let items = payload["items"] as? [[String: Any]],
              let totalValue = number(payload["total"]), totalValue >= 0,
              totalValue <= Double(Int.max), totalValue.rounded(.towardZero) == totalValue else {
            throw APIError.schemaChanged
        }
        var dates: [Date] = []
        var samples: [OutputSpeedSample] = []
        for row in items {
            let key = row["api_key"] as? [String: Any]
            guard string(row["api_key_id"] ?? key?["id"]) == keyID else {
                // Never silently mix another device's key into this metric.
                throw APIError.schemaChanged
            }
            guard let timestamp = row["created_at"] as? String,
                  let date = parseDate(timestamp) else { continue }
            dates.append(date)
            guard let id = string(row["id"]), !id.isEmpty,
                  let output = number(row["output_tokens"]), output > 0,
                  let duration = number(row["duration_ms"]), duration > 0,
                  number(row["image_count"]) ?? 0 <= 0,
                  number(row["image_output_tokens"]) ?? 0 <= 0,
                  row["billing_mode"] as? String != "image",
                  row["billing_mode"] as? String != "video" else { continue }
            if let kind = row["request_type"] as? String,
               !["sync", "stream", "ws_v2", "cyber"].contains(kind) { continue }
            if let status = number(row["status_code"]), !(200..<300).contains(status) { continue }
            if row["cancelled"] as? Bool == true || row["success"] as? Bool == false { continue }
            let sample = OutputSpeedSample(id: id, model: row["model"] as? String ?? "未知模型",
                                           date: date, outputTokens: output, durationMilliseconds: duration,
                                           transport: .resolve(requestType: row["request_type"] as? String,
                                                               stream: row["stream"] as? Bool))
            if sample.tokensPerSecond.isFinite { samples.append(sample) }
        }
        return OutputSpeedPage(samples: samples, itemCount: items.count, total: Int(totalValue),
                               oldestDate: dates.min(), allDatesValid: dates.count == items.count)
    }

    static func parseDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        return (value as? NSNumber)?.stringValue
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() { return nil }
        let value = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        guard let value, value.isFinite else { return nil }
        return value
    }
}

struct OutputSpeedService {
    private static let pageSize = 10
    private static let maximumPages = 2

    let api: IceMagicAPIClient
    var keyName = "Mac Mini Codex"

    static func path(keyID: String, page: Int, now: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        var components = URLComponents()
        components.path = "/usage"
        components.queryItems = [
            URLQueryItem(name: "api_key_id", value: keyID),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "page_size", value: String(pageSize)),
            URLQueryItem(name: "sort_by", value: "created_at"),
            URLQueryItem(name: "sort_order", value: "desc"),
            URLQueryItem(name: "start_date", value: formatter.string(from: calendar.date(byAdding: .day, value: -1, to: now) ?? now)),
            URLQueryItem(name: "end_date", value: formatter.string(from: now))
        ]
        return components.string!
    }

    func load(accessToken: String, keyID cachedKeyID: String?, now: Date = Date()) async throws -> (String, OutputSpeedSnapshot) {
        let keyID: String
        if let cachedKeyID { keyID = cachedKeyID }
        else {
            let data = try await api.billingPayload(path: "/keys", accessToken: accessToken)
            guard let resolved = Self.uniqueKeyID(named: keyName, data: data) else {
                throw RemoteBillingError.targetKeyNotFound
            }
            keyID = resolved
        }
        var samples: [String: OutputSpeedSample] = [:]
        var complete = false
        var allDatesValid = true
        var consumed = 0
        // Bounded pagination. If the five-minute window exceeds the bound,
        // show an incomplete state rather than an inaccurate partial average.
        for page in 1...Self.maximumPages {
            try Task.checkCancellation()
            let data = try await api.billingPayload(path: Self.path(keyID: keyID, page: page, now: now), accessToken: accessToken)
            let parsed = try OutputSpeedParser.page(data, keyID: keyID)
            parsed.samples.forEach { samples[$0.id] = $0 }
            consumed += parsed.itemCount
            allDatesValid = allDatesValid && parsed.allDatesValid
            let crossedWindow = parsed.oldestDate.map { $0 < now.addingTimeInterval(-300) } ?? false
            if parsed.itemCount == 0 || consumed >= parsed.total || crossedWindow {
                complete = allDatesValid
                break
            }
        }
        return (keyID, OutputSpeedSnapshot(samples: Array(samples.values), checkedAt: now, windowComplete: complete))
    }

    // Decode only name/id metadata; ignore key secrets present in /keys.
    // Ambiguous names must never silently select an arbitrary device.
    static func uniqueKeyID(named name: String, data: Data) -> String? {
        resolveKey(named: name, boundID: nil, data: data)?.id
    }

    func resolveKey(accessToken: String, boundID: String?) async throws -> (id: String, name: String) {
        let data = try await api.billingPayload(path: "/keys", accessToken: accessToken)
        guard let key = Self.resolveKey(named: keyName, boundID: boundID, data: data) else {
            throw RemoteBillingError.targetKeyNotFound
        }
        return key
    }

    static func resolveKey(named name: String, boundID: String?, data: Data) -> (id: String, name: String)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        // Unwrap only documented list containers. Do not descend into a key's
        // group/user metadata: those objects also have name/id fields.
        func keyRows(_ value: Any, depth: Int = 0) -> [[String: Any]] {
            guard depth < 5 else { return [] }
            if let rows = value as? [[String: Any]] { return rows }
            guard let object = value as? [String: Any] else { return [] }
            for field in ["data", "items", "keys", "api_keys"] {
                if let child = object[field] { return keyRows(child, depth: depth + 1) }
            }
            return []
        }
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = keyRows(root).compactMap { row -> (id: String, name: String)? in
            guard let candidate = row["name"] as? String,
                  let cleanName = OutputSpeedKeySelection.cleaned(candidate) else { return nil }
            let id: String?
            if let string = row["id"] as? String { id = string }
            else if let number = row["id"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                id = number.stringValue
            } else { id = nil }
            guard let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if let boundID {
                guard id == boundID else { return nil }
            } else {
                guard cleanName.caseInsensitiveCompare(target) == .orderedSame else { return nil }
            }
            return (id, cleanName)
        }
        let ids = Set(matches.map(\.id))
        let names = Set(matches.map(\.name))
        return ids.count == 1 && names.count == 1 ? matches.first : nil
    }
}
