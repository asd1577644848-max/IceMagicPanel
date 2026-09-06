import Foundation

struct RemoteBillingSnapshot {
    let pricing: PricingSnapshot
    let calibration: BillingCalibration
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

    func load(accessToken: String, range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) async throws -> RemoteBillingSnapshot {
        async let channelData = api.billingPayload(path: "/channels/available", accessToken: accessToken)
        async let keyData = api.billingPayload(path: "/keys", accessToken: accessToken)
        let (channels, keys) = try await (channelData, keyData)
        let pricingSnapshot = try pricing.makeSnapshot(from: channels, capturedAt: now)
        guard let keyID = APIKeyResolver.keyID(named: targetKeyName, in: keys) else {
            throw RemoteBillingError.targetKeyNotFound
        }
        let stats = try await api.billingPayload(path: usageStatsPath(range: range, keyID: keyID, now: now, calendar: calendar), accessToken: accessToken)
        guard let totals = UsageStatsResolver.totals(in: stats) else {
            throw RemoteBillingError.usageStatsInvalid
        }
        return RemoteBillingSnapshot(
            pricing: pricingSnapshot,
            calibration: BillingCalibration(actualCost: totals.actualCost, actualTokens: totals.totalTokens, updatedAt: now, keyName: targetKeyName)
        )
    }

    private func usageStatsPath(range: TaskUsageRange, keyID: String, now: Date, calendar: Calendar) -> String {
        var components = URLComponents()
        components.path = "/usage/stats"
        var query = [URLQueryItem(name: "api_key_id", value: keyID)]
        if range == .all {
            query.append(URLQueryItem(name: "period", value: "all"))
        } else if let interval = range.interval(now: now, calendar: calendar) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            query.append(URLQueryItem(name: "start_date", value: formatter.string(from: interval.start)))
            query.append(URLQueryItem(name: "end_date", value: formatter.string(from: interval.end)))
        }
        components.queryItems = query
        return components.string ?? "/usage/stats"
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
