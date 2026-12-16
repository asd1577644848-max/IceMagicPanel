import Foundation

struct RemoteBillingSnapshot {
    // Nil means the server reported no unique effective rate for this key.
    // Calibration still proceeds, but new local events remain unpriced.
    let pricing: PricingSnapshot?
    let rateObservation: PricingRateObservation
    let calibration: BillingCalibration
    let serverModels: [ServerModelUsage]
}

enum RemoteBillingError: LocalizedError {
    case targetKeyNotFound
    case usageStatsInvalid

    var errorDescription: String? {
        switch self {
        case .targetKeyNotFound: return "未找到 Mac Mini Codex API Key"
        case .usageStatsInvalid: return "服务器账单字段无法识别"
        }
    }
}

struct RemoteBillingService {
    private let api: IceMagicAPIClient
    private let pricing = PricingService()
    private let targetKeyName = "Mac Mini Codex"

    init(api: IceMagicAPIClient) {
        self.api = api
    }

    func load(accessToken: String, selection: TaskUsageSelection, now: Date = Date(), calendar: Calendar = .current) async throws -> RemoteBillingSnapshot {
        try Task.checkCancellation()
        async let keyData = api.billingPayload(path: "/keys", accessToken: accessToken)
        let keys = try await keyData
        guard let keyID = APIKeyResolver.keyID(named: targetKeyName, in: keys) else {
            throw RemoteBillingError.targetKeyNotFound
        }
        async let statsData = api.billingPayload(path: Self.usageStatsPath(selection: selection, keyID: keyID, now: now, calendar: calendar), accessToken: accessToken)
        let stats = try await statsData
        guard let totals = UsageStatsResolver.totals(in: stats) else {
            throw RemoteBillingError.usageStatsInvalid
        }
        let ratePayload: Data?
        if let path = Self.rateSnapshotPath(selection: selection, keyID: keyID, now: now, calendar: calendar) {
            ratePayload = try? await api.billingPayload(path: path, accessToken: accessToken)
        } else {
            ratePayload = nil
        }
        let rateObservation = ratePayload.map { GroupRateResolver.observation(in: $0, capturedAt: now) }
            ?? PricingRateObservation(multipliers: [], capturedAt: now, source: "usage-dashboard-snapshot-v2-unavailable")
        let rateEvidence = Self.rateEvidence(for: selection, observation: rateObservation, now: now, calendar: calendar)
        try Task.checkCancellation()
        let pricingSnapshot: PricingSnapshot?
        if rateEvidence.verification == .currentVerified,
           let multiplier = rateEvidence.multiplier,
           let channels = try? await api.billingPayload(path: "/channels/available", accessToken: accessToken) {
            pricingSnapshot = try? pricing.makeSnapshot(from: channels, accountMultiplier: multiplier, capturedAt: now)
        } else {
            pricingSnapshot = nil
        }
        try Task.checkCancellation()
        return RemoteBillingSnapshot(
            pricing: pricingSnapshot,
            rateObservation: rateObservation,
            calibration: BillingCalibration(actualCost: totals.actualCost, actualTokens: totals.totalTokens, updatedAt: now, keyName: targetKeyName, rateEvidence: rateEvidence),
            serverModels: ratePayload.map(ServerModelUsageResolver.usages(in:)) ?? []
        )
    }

    // The platform treats an unrecognized `period=all` as a short default
    // window. An explicit early start date is the verified server-side
    // lifetime query for one API key.
    static func usageStatsPath(range: TaskUsageRange, keyID: String, now: Date, calendar: Calendar) -> String {
        usageStatsPath(selection: .preset(range), keyID: keyID, now: now, calendar: calendar)
    }

    static func usageStatsPath(selection: TaskUsageSelection, keyID: String, now: Date, calendar: Calendar) -> String {
        var components = URLComponents()
        components.path = "/usage/stats"
        var query = [URLQueryItem(name: "api_key_id", value: keyID)]
        let interval: DateInterval?
        if case .preset(.all) = selection {
            var start = DateComponents()
            start.calendar = calendar
            start.timeZone = calendar.timeZone
            start.year = 2000
            start.month = 1
            start.day = 1
            interval = calendar.date(from: start).map {
                DateInterval(
                    start: $0,
                    end: calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
                )
            }
        } else {
            interval = selection.interval(now: now, calendar: calendar)
        }
        if let interval {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            query.append(URLQueryItem(name: "start_date", value: formatter.string(from: interval.start)))
            // The usage endpoint treats end_date as inclusive. Local ranges
            // are half-open, so map [start, end) to its final calendar day.
            let inclusiveEnd = calendar.date(byAdding: .day, value: -1, to: interval.end) ?? interval.end
            query.append(URLQueryItem(name: "end_date", value: formatter.string(from: inclusiveEnd)))
        }
        components.queryItems = query
        return components.string ?? "/usage/stats"
    }

    // This is the same authenticated aggregate used by the platform's
    // "分组使用分布" panel. It contains the key's effective rate group but no
    // local task content. Use today only: historical ranges may legitimately
    // contain several old pricing groups.
    static func rateSnapshotPath(keyID: String, now: Date, calendar: Calendar) -> String {
        rateSnapshotPath(selection: .preset(.today), keyID: keyID, now: now, calendar: calendar) ?? "/usage/dashboard/snapshot-v2"
    }

    static func rateSnapshotPath(selection: TaskUsageSelection, keyID: String, now: Date, calendar: Calendar) -> String? {
        let interval: DateInterval?
        if case .preset(.all) = selection {
            var start = DateComponents()
            start.calendar = calendar
            start.timeZone = calendar.timeZone
            start.year = 2000
            start.month = 1
            start.day = 1
            interval = calendar.date(from: start).map {
                DateInterval(
                    start: $0,
                    end: calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
                )
            }
        } else {
            interval = selection.interval(now: now, calendar: calendar)
        }
        guard let interval else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        var components = URLComponents()
        components.path = "/usage/dashboard/snapshot-v2"
        components.queryItems = [
            URLQueryItem(name: "api_key_id", value: keyID),
            URLQueryItem(name: "start_date", value: formatter.string(from: interval.start)),
            URLQueryItem(name: "end_date", value: formatter.string(from: calendar.date(byAdding: .day, value: -1, to: interval.end) ?? interval.end)),
            URLQueryItem(name: "granularity", value: "hour"),
            URLQueryItem(name: "include_trend", value: "false"),
            URLQueryItem(name: "include_model_stats", value: "true"),
            URLQueryItem(name: "include_group_stats", value: "true")
        ]
        return components.string
    }

    static func rateEvidence(for selection: TaskUsageSelection, observation: PricingRateObservation, now: Date, calendar: Calendar) -> BillingRateEvidence {
        guard let multiplier = observation.confirmedMultiplier,
              let interval = selection.interval(now: now, calendar: calendar) else {
            return BillingRateEvidence(multiplier: nil, verification: .historicalUnverified, observedAt: observation.capturedAt)
        }
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        let verification: BillingRateVerification = interval.start == today && interval.end == tomorrow
            ? .currentVerified
            : .historicalVerified
        return BillingRateEvidence(multiplier: multiplier, verification: verification, observedAt: observation.capturedAt)
    }
}

enum ServerModelUsageResolver {
    static func usages(in data: Data) -> [ServerModelUsage] {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let candidates = modelDictionaries(in: object)
        var merged = [String: ServerModelUsage]()
        for dictionary in candidates {
            guard let model = string(dictionary["model"] ?? dictionary["model_name"] ?? dictionary["requested_model"])?
                .trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { continue }
            let cost = decimal(dictionary["actual_cost"] ?? dictionary["total_actual_cost"] ?? dictionary["cost"])
            let tokens = integer(dictionary["total_tokens"] ?? dictionary["tokens"])
            guard cost != nil || tokens != nil else { continue }
            let key = model.lowercased()
            if let prior = merged[key] {
                merged[key] = ServerModelUsage(model: prior.model, actualCost: sum(prior.actualCost, cost), totalTokens: sum(prior.totalTokens, tokens))
            } else {
                merged[key] = ServerModelUsage(model: model, actualCost: cost, totalTokens: tokens)
            }
        }
        return merged.values.sorted { $0.model.localizedCaseInsensitiveCompare($1.model) == .orderedAscending }
    }

    private static func modelDictionaries(in value: Any) -> [[String: Any]] {
        if let dictionary = value as? [String: Any] {
            var result = [[String: Any]]()
            for (key, child) in dictionary {
                if key.lowercased().contains("model"), let rows = child as? [[String: Any]] {
                    result += rows
                    continue
                }
                if key.lowercased().contains("model"), let rows = child as? [Any] {
                    result += rows.compactMap { $0 as? [String: Any] }
                    continue
                }
                result += modelDictionaries(in: child)
            }
            return result
        }
        if let array = value as? [Any] { return array.flatMap(modelDictionaries(in:)) }
        return []
    }

    private static func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private static func decimal(_ value: Any?) -> Decimal? {
        if let value = value as? NSDecimalNumber { return value.decimalValue }
        if let value = value as? NSNumber { return Decimal(string: value.stringValue, locale: Locale(identifier: "en_US_POSIX")) }
        if let value = value as? String { return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) }
        return nil
    }

    private static func integer(_ value: Any?) -> Int64? {
        if let value = value as? NSNumber { return value.int64Value }
        if let value = value as? String { return Int64(value) }
        return nil
    }

    private static func sum(_ lhs: Decimal?, _ rhs: Decimal?) -> Decimal? {
        switch (lhs, rhs) { case let (.some(a), .some(b)): return a + b; case (.some, .none): return lhs; case (.none, .some): return rhs; case (.none, .none): return nil }
    }

    private static func sum(_ lhs: Int64?, _ rhs: Int64?) -> Int64? {
        switch (lhs, rhs) { case let (.some(a), .some(b)): return a + b; case (.some, .none): return lhs; case (.none, .some): return rhs; case (.none, .none): return nil }
    }
}

enum GroupRateResolver {
    static func observation(in data: Data, capturedAt: Date) -> PricingRateObservation {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return PricingRateObservation(multipliers: [], capturedAt: capturedAt, source: "usage-dashboard-snapshot-v2")
        }
        let parsed = groupDictionaries(in: object)
            .compactMap { dictionary -> Decimal? in
                let name = string(dictionary["group_name"] ?? dictionary["name"])
                return name.flatMap(multiplier(in:))
            }
        let unique = Set(parsed).sorted { NSDecimalNumber(decimal: $0).compare(NSDecimalNumber(decimal: $1)) == .orderedAscending }
        return PricingRateObservation(
            multipliers: unique,
            capturedAt: capturedAt,
            source: "usage-dashboard-snapshot-v2"
        )
    }

    private static func groupDictionaries(in value: Any) -> [[String: Any]] {
        if let dictionary = value as? [String: Any] {
            var result: [[String: Any]] = []
            if dictionary["group_name"] != nil || dictionary["group_id"] != nil { result.append(dictionary) }
            for child in dictionary.values { result += groupDictionaries(in: child) }
            return result
        }
        if let array = value as? [Any] { return array.flatMap(groupDictionaries(in:)) }
        return []
    }

    private static func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private static func multiplier(in groupName: String) -> Decimal? {
        let pattern = "(?i)(?:^|[^0-9])([0-9]+(?:\\.[0-9]+)?)\\s*[x](?:$|[^a-z])"
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: groupName, range: NSRange(groupName.startIndex..., in: groupName)),
              let range = Range(match.range(at: 1), in: groupName) else { return nil }
        return Decimal(string: String(groupName[range]), locale: Locale(identifier: "en_US_POSIX"))
    }
}

enum APIKeyResolver {
    static func keyID(named targetName: String, in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return dictionaries(in: object).first { dictionary in
            guard let name = string(dictionary["name"]), let id = string(dictionary["id"]) else { return false }
            return name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(targetName) == .orderedSame && !id.isEmpty
        }.flatMap { string($0["id"]) }
    }

    private static func dictionaries(in value: Any) -> [[String: Any]] {
        if let dictionary = value as? [String: Any] {
            return [dictionary] + dictionary.values.flatMap(dictionaries(in:))
        }
        if let array = value as? [Any] { return array.flatMap(dictionaries(in:)) }
        return []
    }

    private static func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }
}

enum UsageStatsResolver {
    struct Totals: Equatable {
        let actualCost: Decimal
        let totalTokens: Int64?
    }

    static func totals(in data: Data) -> Totals? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return dictionaries(in: object).lazy.compactMap { dictionary in
            guard let cost = decimal(dictionary["actual_cost"] ?? dictionary["total_actual_cost"]) else { return nil }
            return Totals(actualCost: cost, totalTokens: integer(dictionary["total_tokens"]))
        }.first
    }

    private static func dictionaries(in value: Any) -> [[String: Any]] {
        if let dictionary = value as? [String: Any] {
            return [dictionary] + dictionary.values.flatMap(dictionaries(in:))
        }
        if let array = value as? [Any] { return array.flatMap(dictionaries(in:)) }
        return []
    }

    private static func decimal(_ value: Any?) -> Decimal? {
        if let value = value as? NSDecimalNumber { return value.decimalValue }
        if let value = value as? NSNumber { return Decimal(string: value.stringValue, locale: Locale(identifier: "en_US_POSIX")) }
        if let value = value as? String { return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) }
        return nil
    }

    private static func integer(_ value: Any?) -> Int64? {
        if let value = value as? NSNumber { return value.int64Value }
        if let value = value as? String { return Int64(value) }
        return nil
    }
}
