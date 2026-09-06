import Foundation
import CryptoKit

struct PricingSnapshot: Equatable {
    let rules: [ModelPricingRule]
    let capturedAt: Date
    let version: String
}

enum PricingServiceError: LocalizedError {
    case invalidPayload
    case noUsablePrices

    var errorDescription: String? {
        switch self {
        case .invalidPayload: return "模型价格响应无法识别"
        case .noUsablePrices: return "模型价格响应没有可用定价"
        }
    }
}

// Converts the authenticated available-channels response into immutable local
// pricing rules. It has no network or credential access by design.
struct PricingService {
    static let accountMultiplier = Decimal(string: "0.16", locale: Locale(identifier: "en_US_POSIX"))!

    func makeSnapshot(from data: Data, capturedAt: Date = Date()) throws -> PricingSnapshot {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw PricingServiceError.invalidPayload
        }
        let candidates = priceCandidates(in: object)
        var unversionedRules: [ModelPricingRule] = []
        var seenModels = Set<String>()
        for candidate in candidates {
            guard let model = candidate.model,
                  !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let input = decimalValue(candidate.pricing["input_price"]),
                  let cacheRead = decimalValue(candidate.pricing["cache_read_price"]),
                  let cacheWrite = decimalValue(candidate.pricing["cache_write_price"]),
                  let output = decimalValue(candidate.pricing["output_price"]),
                  input >= 0, cacheRead >= 0, cacheWrite >= 0, output >= 0 else { continue }
            let normalizedModel = model.lowercased()
            guard seenModels.insert(normalizedModel).inserted else { continue }
            unversionedRules.append(ModelPricingRule(
                id: nil,
                model: model,
                inputPricePerMillion: input,
                cacheReadPricePerMillion: cacheRead,
                cacheWritePricePerMillion: cacheWrite,
                outputPricePerMillion: output,
                accountMultiplier: Self.accountMultiplier,
                sourceMultiplier: decimalValue(candidate.sourceMultiplier),
                capturedAt: capturedAt,
                version: ""
            ))
        }
        guard !unversionedRules.isEmpty else { throw PricingServiceError.noUsablePrices }

        let version = version(for: unversionedRules)
        let rules = unversionedRules.map { rule in
            ModelPricingRule(
                id: nil,
                model: rule.model,
                inputPricePerMillion: rule.inputPricePerMillion,
                cacheReadPricePerMillion: rule.cacheReadPricePerMillion,
                cacheWritePricePerMillion: rule.cacheWritePricePerMillion,
                outputPricePerMillion: rule.outputPricePerMillion,
                accountMultiplier: rule.accountMultiplier,
                sourceMultiplier: rule.sourceMultiplier,
                capturedAt: capturedAt,
                version: version
            )
        }
        return PricingSnapshot(rules: rules, capturedAt: capturedAt, version: version)
    }

    private func priceCandidates(in value: Any) -> [PricingCandidate] {
        if let dictionary = value as? [String: Any] {
            let nestedPricing = dictionary["pricing"] as? [String: Any]
            let directPricing = nestedPricing == nil && dictionary["input_price"] != nil ? dictionary : nil
            var result: [PricingCandidate] = []
            if let pricing = nestedPricing ?? directPricing {
                let name = stringValue(dictionary["model"] ?? dictionary["model_name"])
                    ?? (nestedPricing == nil ? nil : stringValue(dictionary["name"]))
                result.append(PricingCandidate(
                    model: name,
                    pricing: pricing,
                    sourceMultiplier: dictionary["rate_multiplier"] ?? dictionary["multiplier"] ?? pricing["multiplier"]
                ))
            }
            for child in dictionary.values {
                result += priceCandidates(in: child)
            }
            return result
        }
        if let array = value as? [Any] {
            return array.flatMap(priceCandidates(in:))
        }
        return []
    }

    private struct PricingCandidate {
        let model: String?
        let pricing: [String: Any]
        let sourceMultiplier: Any?
    }

    private func version(for rules: [ModelPricingRule]) -> String {
        let canonical = rules
            .sorted { $0.model.localizedCaseInsensitiveCompare($1.model) == .orderedAscending }
            .map { rule in
                [
                    rule.model.lowercased(),
                    decimalText(rule.inputPricePerMillion),
                    decimalText(rule.cacheReadPricePerMillion),
                    decimalText(rule.cacheWritePricePerMillion),
                    decimalText(rule.outputPricePerMillion),
                    decimalText(rule.accountMultiplier),
                    rule.sourceMultiplier.map(decimalText) ?? ""
                ].joined(separator: "|")
            }
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "pricing-v1-\(digest.prefix(16))"
    }

    private func stringValue(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private func decimalValue(_ value: Any?) -> Decimal? {
        if let value = value as? NSDecimalNumber { return value.decimalValue }
        if let value = value as? NSNumber { return Decimal(string: value.stringValue, locale: Locale(identifier: "en_US_POSIX")) }
        if let value = value as? String { return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) }
        return nil
    }

    private func decimalText(_ value: Decimal) -> String {
        NSDecimalNumber(decimal: value).stringValue
    }
}
