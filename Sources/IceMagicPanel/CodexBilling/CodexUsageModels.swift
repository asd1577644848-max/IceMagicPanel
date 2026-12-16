import Foundation

struct TokenBreakdown: Equatable, Sendable {
    var input: Int64
    var cachedInput: Int64
    var cacheWriteInput: Int64
    var output: Int64
    var reasoningOutput: Int64
    var total: Int64

    static let zero = TokenBreakdown(input: 0, cachedInput: 0, cacheWriteInput: 0, output: 0, reasoningOutput: 0, total: 0)

    init(input: Int64, cachedInput: Int64, cacheWriteInput: Int64, output: Int64, reasoningOutput: Int64, total: Int64) {
        self.input = input
        self.cachedInput = cachedInput
        self.cacheWriteInput = cacheWriteInput
        self.output = output
        self.reasoningOutput = reasoningOutput
        self.total = total
    }

    init?(dictionary: [String: Any]) {
        func number(_ key: String) -> Int64? {
            if let value = dictionary[key] as? NSNumber { return value.int64Value }
            if let value = dictionary[key] as? String, let parsed = Int64(value) { return parsed }
            return nil
        }
        guard let input = number("input_tokens"),
              let cachedInput = number("cached_input_tokens"),
              let cacheWriteInput = number("cache_write_input_tokens"),
              let output = number("output_tokens"),
              let reasoningOutput = number("reasoning_output_tokens"),
              let total = number("total_tokens"),
              [input, cachedInput, cacheWriteInput, output, reasoningOutput, total].allSatisfy({ $0 >= 0 }) else { return nil }
        self.init(input: input, cachedInput: cachedInput, cacheWriteInput: cacheWriteInput, output: output, reasoningOutput: reasoningOutput, total: total)
    }

    func delta(from prior: TokenBreakdown) -> TokenBreakdown? {
        guard total >= prior.total else { return nil }
        return TokenBreakdown(
            input: max(0, input - prior.input),
            cachedInput: max(0, cachedInput - prior.cachedInput),
            cacheWriteInput: max(0, cacheWriteInput - prior.cacheWriteInput),
            output: max(0, output - prior.output),
            reasoningOutput: max(0, reasoningOutput - prior.reasoningOutput),
            total: total - prior.total
        )
    }
}

struct CodexThreadContext: Sendable {
    let threadID: String
    let model: String
    let projectPath: String
    let timestamp: Date
    let ordinal: Int64
}

struct CodexUsageSnapshot: Sendable {
    let threadID: String
    let turnID: String
    let responseID: String
    let timestamp: Date
    let ordinal: Int64
    let threadUsage: TokenBreakdown
    let sourcePath: String
}

enum CodexSessionEvent: Sendable {
    case context(CodexThreadContext)
    case snapshot(CodexUsageSnapshot)
}

enum TaskUsageRange: String, CaseIterable, Identifiable {
    case today
    case yesterday
    case days7
    case days30
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "今日"
        case .yesterday: return "昨天"
        case .days7: return "近 7 天"
        case .days30: return "近 30 天"
        case .all: return "累计"
        }
    }

    func interval(now: Date = Date(), calendar: Calendar = .current) -> DateInterval? {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .today:
            return DateInterval(start: today, end: calendar.date(byAdding: .day, value: 1, to: today)!)
        case .yesterday:
            let start = calendar.date(byAdding: .day, value: -1, to: today)!
            return DateInterval(start: start, end: today)
        case .days7:
            return DateInterval(start: calendar.date(byAdding: .day, value: -6, to: today)!, end: calendar.date(byAdding: .day, value: 1, to: today)!)
        case .days30:
            return DateInterval(start: calendar.date(byAdding: .day, value: -29, to: today)!, end: calendar.date(byAdding: .day, value: 1, to: today)!)
        case .all:
            return nil
        }
    }
}

// Presets remain stable range identifiers. A custom selection carries its own
// calendar dates so local aggregation and the server query cannot diverge.
enum TaskUsageSelection: Equatable, Sendable {
    case preset(TaskUsageRange)
    case custom(startDate: Date, endDate: Date)

    var cacheID: String {
        switch self {
        case .preset(let range): return range.rawValue
        case .custom: return "custom"
        }
    }

    func interval(now: Date = Date(), calendar: Calendar = .current) -> DateInterval? {
        switch self {
        case .preset(let range):
            return range.interval(now: now, calendar: calendar)
        case .custom(let startDate, let endDate):
            let start = calendar.startOfDay(for: min(startDate, endDate))
            let lastDay = calendar.startOfDay(for: max(startDate, endDate))
            guard let end = calendar.date(byAdding: .day, value: 1, to: lastDay) else { return nil }
            return DateInterval(start: start, end: end)
        }
    }
}

// Display-only what-if estimate. Never used for reconciliation or persisted
// as historical ledger pricing; the recorded snapshot may be stale/offline.
struct CurrentPriceReference: Equatable {
    let amount: Decimal
    let coveredTokens: Int64
    let totalTokens: Int64
    let multiplier: Decimal
    let version: String
    let observedAt: Date

    var isPartial: Bool { coveredTokens < totalTokens }
}

struct BillingRankRow: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let tokens: Int64
    let estimatedCost: Decimal?
    let unpricedTokens: Int64
    var currentPriceReference: CurrentPriceReference? = nil

    var amountLabel: String {
        if let reference = currentPriceReference {
            return "\(reference.isPartial ? "部分参考" : "参考")≈\(TaskUsageFormat.currency(reference.amount))"
        }
        if unpricedTokens > 0 {
            return estimatedCost.map { "已估 \(TaskUsageFormat.currency($0))（部分）" } ?? "历史计费待确认"
        }
        return TaskUsageFormat.currency(estimatedCost)
    }
}

struct TaskUsageReport: Equatable {
    let totalTokens: Int64
    let estimatedCost: Decimal?
    let unpricedTokens: Int64
    let taskRows: [BillingRankRow]
    let projectRows: [BillingRankRow]
    let modelRows: [BillingRankRow]
    let latestEventAt: Date?
    let localUpdatedAt: Date
    let pricingEvidence: PricingEvidenceSummary

    init(
        totalTokens: Int64,
        estimatedCost: Decimal?,
        unpricedTokens: Int64,
        taskRows: [BillingRankRow],
        projectRows: [BillingRankRow],
        modelRows: [BillingRankRow],
        latestEventAt: Date?,
        localUpdatedAt: Date,
        pricingEvidence: PricingEvidenceSummary = .empty
    ) {
        self.totalTokens = totalTokens
        self.estimatedCost = estimatedCost
        self.unpricedTokens = unpricedTokens
        self.taskRows = taskRows
        self.projectRows = projectRows
        self.modelRows = modelRows
        self.latestEventAt = latestEventAt
        self.localUpdatedAt = localUpdatedAt
        self.pricingEvidence = pricingEvidence
    }
}

// A locally calculated price is useful immediately, but its historical rate
// must remain auditable. The app never presents an inferred prior multiplier
// as a server-verified one.
enum PricingEvidence: String, Equatable {
    case unpriced = "unpriced"
    case currentSnapshot = "current-snapshot"
    case boundaryPending = "boundary-pending"
    case legacyCurrentRate = "legacy-current-rate"
}

struct PricingEvidenceSummary: Equatable {
    let currentSnapshotTokens: Int64
    let boundaryPendingTokens: Int64
    let legacyCurrentRateTokens: Int64
    let unpricedTokens: Int64

    static let empty = PricingEvidenceSummary(
        currentSnapshotTokens: 0,
        boundaryPendingTokens: 0,
        legacyCurrentRateTokens: 0,
        unpricedTokens: 0
    )

    var hasHistoricalUncertainty: Bool {
        boundaryPendingTokens > 0 || legacyCurrentRateTokens > 0
    }
}

enum BillingRateVerification: String, Equatable {
    case currentVerified = "current-verified"
    case historicalVerified = "historical-verified"
    case historicalUnverified = "historical-unverified"
    case unavailable = "unavailable"

    var isHistorical: Bool {
        self == .historicalVerified || self == .historicalUnverified
    }
}

struct BillingRateEvidence: Equatable {
    let multiplier: Decimal?
    let verification: BillingRateVerification
    let observedAt: Date

    static let unavailable = BillingRateEvidence(
        multiplier: nil,
        verification: .unavailable,
        observedAt: Date(timeIntervalSince1970: 0)
    )
}

struct BillingCalibration: Equatable {
    let actualCost: Decimal
    let actualTokens: Int64?
    let updatedAt: Date
    let keyName: String
    let rateEvidence: BillingRateEvidence

    init(
        actualCost: Decimal,
        actualTokens: Int64?,
        updatedAt: Date,
        keyName: String,
        rateEvidence: BillingRateEvidence = .unavailable
    ) {
        self.actualCost = actualCost
        self.actualTokens = actualTokens
        self.updatedAt = updatedAt
        self.keyName = keyName
        self.rateEvidence = rateEvidence
    }
}

struct BillingReconciliation: Equatable {
    let localEstimatedCost: Decimal?
    let serverActualCost: Decimal
    let serverActualTokens: Int64?
    let unallocatedCost: Decimal
    let updatedAt: Date
    let keyName: String

    // A positive value identifies server-billed token usage which cannot be
    // attached to any local JSONL event. Its cost remains unallocated.
    let serverOnlyTokens: Int64?
}

// Server-side aggregation is intentionally kept separate from local task
// attribution. A matching model name makes a row comparable, not exact.
struct ServerModelUsage: Identifiable, Equatable {
    let model: String
    let actualCost: Decimal?
    let totalTokens: Int64?

    var id: String { model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

struct ServerModelComparison: Identifiable, Equatable {
    let model: String
    let localTokens: Int64
    let localEstimatedCost: Decimal?
    let serverTokens: Int64?
    let serverActualCost: Decimal?

    var id: String { model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    var costDifference: Decimal? {
        guard let localEstimatedCost, let serverActualCost else { return nil }
        return serverActualCost - localEstimatedCost
    }
}

struct TaskBillingPresentation: Equatable {
    let report: TaskUsageReport
    let calibration: BillingCalibration?

    var difference: Decimal? {
        guard let estimated = report.estimatedCost, let calibration else { return nil }
        return calibration.actualCost - estimated
    }
}

struct ModelPricingRule: Equatable, TokenCostSchedule {
    let id: Int64?
    let model: String
    let inputPricePerToken: Decimal
    let cacheReadPricePerToken: Decimal
    let cacheWritePricePerToken: Decimal
    let outputPricePerToken: Decimal
    let accountMultiplier: Decimal
    // Kept for auditability only until the platform defines whether this value
    // is already reflected in the four source prices.
    let sourceMultiplier: Decimal?
    let capturedAt: Date
    let version: String

    init(
        id: Int64?,
        model: String,
        inputPricePerToken: Decimal,
        cacheReadPricePerToken: Decimal,
        cacheWritePricePerToken: Decimal,
        outputPricePerToken: Decimal,
        accountMultiplier: Decimal,
        sourceMultiplier: Decimal? = nil,
        capturedAt: Date,
        version: String
    ) {
        self.id = id
        self.model = model
        self.inputPricePerToken = inputPricePerToken
        self.cacheReadPricePerToken = cacheReadPricePerToken
        self.cacheWritePricePerToken = cacheWritePricePerToken
        self.outputPricePerToken = outputPricePerToken
        self.accountMultiplier = accountMultiplier
        self.sourceMultiplier = sourceMultiplier
        self.capturedAt = capturedAt
        self.version = version
    }

}

enum TaskUsageFormat {
    static func tokens(_ value: Int64) -> String {
        if value >= 1_000_000_000 { return String(format: "%.2fB", Double(value) / 1_000_000_000) }
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return "\(value)"
    }

    static func currency(_ value: Decimal?) -> String {
        guard let value else { return "待定价" }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.numberStyle = .currency
        formatter.currencyCode = "CNY"
        formatter.currencySymbol = "¥"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "¥0.00"
    }

    static func multiplier(_ value: Decimal) -> String {
        let number = NSDecimalNumber(decimal: value)
        return "\(number.stringValue)x"
    }
}
