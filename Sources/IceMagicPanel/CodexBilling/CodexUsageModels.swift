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

struct BillingRankRow: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let tokens: Int64
    let estimatedCost: Decimal?
    let unpricedTokens: Int64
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
}

struct BillingCalibration: Equatable {
    let actualCost: Decimal
    let actualTokens: Int64?
    let updatedAt: Date
    let keyName: String
}

struct BillingReconciliation: Equatable {
    let localEstimatedCost: Decimal?
    let serverActualCost: Decimal
    let serverActualTokens: Int64?
    let unallocatedCost: Decimal
    let updatedAt: Date
    let keyName: String
}

struct TaskBillingPresentation: Equatable {
    let report: TaskUsageReport
    let calibration: BillingCalibration?

    var difference: Decimal? {
        guard let estimated = report.estimatedCost, let calibration else { return nil }
        return calibration.actualCost - estimated
    }
}

struct ModelPricingRule: Equatable {
    let id: Int64?
    let model: String
    let inputPricePerMillion: Decimal
    let cacheReadPricePerMillion: Decimal
    let cacheWritePricePerMillion: Decimal
    let outputPricePerMillion: Decimal
    let accountMultiplier: Decimal
    // Kept for auditability only until the platform defines whether this value
    // is already reflected in the four source prices.
    let sourceMultiplier: Decimal?
    let capturedAt: Date
    let version: String

    init(
        id: Int64?,
        model: String,
        inputPricePerMillion: Decimal,
        cacheReadPricePerMillion: Decimal,
        cacheWritePricePerMillion: Decimal,
        outputPricePerMillion: Decimal,
        accountMultiplier: Decimal,
        sourceMultiplier: Decimal? = nil,
        capturedAt: Date,
        version: String
    ) {
        self.id = id
        self.model = model
        self.inputPricePerMillion = inputPricePerMillion
        self.cacheReadPricePerMillion = cacheReadPricePerMillion
        self.cacheWritePricePerMillion = cacheWritePricePerMillion
        self.outputPricePerMillion = outputPricePerMillion
        self.accountMultiplier = accountMultiplier
        self.sourceMultiplier = sourceMultiplier
        self.capturedAt = capturedAt
        self.version = version
    }

    func estimate(for usage: TokenBreakdown) -> Decimal {
        let standardInput = max(0, usage.input - usage.cachedInput - usage.cacheWriteInput)
        let million = Decimal(1_000_000)
        let sourceCost = Decimal(standardInput) / million * inputPricePerMillion
            + Decimal(usage.cachedInput) / million * cacheReadPricePerMillion
            + Decimal(usage.cacheWriteInput) / million * cacheWritePricePerMillion
            + Decimal(usage.output) / million * outputPricePerMillion
        return sourceCost * accountMultiplier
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
        return "¥\(NSDecimalNumber(decimal: value).stringValue)"
    }
}
