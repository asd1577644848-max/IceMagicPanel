import Foundation

protocol TokenCostSchedule {
    var inputPricePerToken: Decimal { get }
    var cacheReadPricePerToken: Decimal { get }
    var cacheWritePricePerToken: Decimal { get }
    var outputPricePerToken: Decimal { get }
    var accountMultiplier: Decimal { get }
}

extension TokenCostSchedule {
    func estimate(for usage: TokenBreakdown) -> Decimal {
        let standardInput = max(0, usage.input - usage.cachedInput - usage.cacheWriteInput)
        let sourceCost = Decimal(standardInput) * inputPricePerToken
            + Decimal(usage.cachedInput) * cacheReadPricePerToken
            + Decimal(usage.cacheWriteInput) * cacheWritePricePerToken
            + Decimal(usage.output) * outputPricePerToken
        // Reasoning is already included in output, never added twice.
        return sourceCost * accountMultiplier
    }
}
