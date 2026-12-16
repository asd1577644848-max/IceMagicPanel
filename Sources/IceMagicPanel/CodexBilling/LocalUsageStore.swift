import Foundation
import SQLite3

final class LocalUsageStore {
    private static let earliestValidEventTime = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
    private static let ledgerScanSchemaVersion = "4"

    private struct PreservedPricing {
        let cost: String
        let version: String
    }

    struct PricingSnapshotTransition: Equatable {
        let version: String
        let capturedAt: Date
        let priorObservedAt: Date?
        let hasRateBoundary: Bool
        let changedModelNames: Set<String>

        var isRateChange: Bool { hasRateBoundary || !changedModelNames.isEmpty }

        func requiresBoundary(for model: String) -> Bool {
            hasRateBoundary || changedModelNames.contains(model.lowercased())
        }
    }

    struct PricingRateObservationTransition: Equatable {
        let observation: PricingRateObservation
        let priorObservedAt: Date?
        let priorConfirmedMultiplier: Decimal?

        var requiresBoundary: Bool {
            guard let confirmed = observation.confirmedMultiplier else { return true }
            guard let priorConfirmedMultiplier else { return priorObservedAt != nil }
            return confirmed != priorConfirmedMultiplier
        }
    }

    struct ScanSummary: Equatable {
        let filesScanned: Int
        let newEvents: Int
        let malformedLines: Int
        let truncatedFiles: Int
    }

    private struct SessionFileState {
        let offset: UInt64
        let threadID: String?
    }

    private struct StoredPricingRule: TokenCostSchedule {
        let model: String
        let inputPricePerToken: Decimal
        let cacheReadPricePerToken: Decimal
        let cacheWritePricePerToken: Decimal
        let outputPricePerToken: Decimal
        let accountMultiplier: Decimal
        let version: String

    }

    private var database: OpaquePointer?
    private let reader = CodexSessionReader()
    private let titleIndexURL: URL

    init(
        databaseURL: URL = LocalUsageStore.defaultDatabaseURL(),
        titleIndexURL: URL = CodexTaskTitleIndex.defaultURL()
    ) throws {
        self.titleIndexURL = titleIndexURL
        let manager = FileManager.default
        try manager.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: databaseURL.deletingLastPathComponent().path)
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw StoreError.openFailed
        }
        sqlite3_busy_timeout(database, 3_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA foreign_keys=ON")
        try createSchema()
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
    }

    deinit {
        sqlite3_close(database)
    }

    static func defaultDatabaseURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support
            .appendingPathComponent("cn.icemagic.panel", isDirectory: true)
            .appendingPathComponent("codex-usage.sqlite", isDirectory: false)
    }

    static func defaultSessionRoots() -> [URL] {
        let codexRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        return ["archived_sessions", "sessions"].map {
            codexRoot.appendingPathComponent($0, isDirectory: true)
        }
    }

    func scanSessions() throws -> ScanSummary {
        try scanSessions(rootURLs: Self.defaultSessionRoots())
    }

    func scanSessions(rootURL: URL) throws -> ScanSummary {
        try scanSessions(rootURLs: [rootURL])
    }

    func scanSessions(rootURLs: [URL]) throws -> ScanSummary {
        try Task.checkCancellation()
        try rebuildDerivedLedgerForArchivedSessionSupportIfNeeded()
        try syncThreadTitlesFromIndex()
        let files = try sessionFiles(in: rootURLs)
        guard !files.isEmpty else {
            return ScanSummary(filesScanned: 0, newEvents: 0, malformedLines: 0, truncatedFiles: 0)
        }
        try repairLegacyEpochTimestampsIfNeeded(using: files)

        var scanned = 0
        var inserted = 0
        var malformed = 0
        var truncated = 0
        var highWaterCache: [String: TokenBreakdown] = [:]
        var contextCache: [String: (model: String, projectPath: String)] = [:]
        let preservedPricing = try loadRebuildPricingCache()

        for file in files {
            try Task.checkCancellation()
            let state = try storedFileState(for: file.path)
            let result = try reader.scan(url: file, fromOffset: state.offset, knownThreadID: state.threadID)
            guard result.nextOffset != state.offset || !result.events.isEmpty || result.wasTruncated else { continue }
            try execute("BEGIN IMMEDIATE")
            do {
                for event in result.events {
                    try Task.checkCancellation()
                    switch event {
                    case .context(let context):
                        try saveContext(context)
                        contextCache[context.threadID] = (context.model, context.projectPath)
                    case .snapshot(let snapshot):
                        let didInsert = try apply(
                            snapshot: snapshot,
                            highWaterCache: &highWaterCache,
                            contextCache: &contextCache,
                            preservedPricing: preservedPricing
                        )
                        if didInsert { inserted += 1 }
                    }
                }
                let resolvedThreadID = result.events.compactMap(threadID(for:)).last ?? state.threadID
                try saveFileState(offset: result.nextOffset, threadID: resolvedThreadID, for: file.path)
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
            scanned += 1
            malformed += result.malformedLines
            if result.wasTruncated { truncated += 1 }
        }
        if truncated == 0 {
            try clearRebuildPricingCache()
        }
        return ScanSummary(filesScanned: scanned, newEvents: inserted, malformedLines: malformed, truncatedFiles: truncated)
    }

    func report(for range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws -> TaskUsageReport {
        try report(for: .preset(range), now: now, calendar: calendar)
    }

    func report(for selection: TaskUsageSelection, now: Date = Date(), calendar: Calendar = .current) throws -> TaskUsageReport {
        let threadTitles = try loadThreadTitles()
        let referenceSnapshot = try latestReferenceSnapshot()
        let referenceRules = referenceSnapshot.map { rulesByNormalizedModel($0.rules) } ?? [:]
        let interval = selection.interval(now: now, calendar: calendar)
        let sql: String
        let bindings: [SQLiteValue]
        let columns = "thread_id, model, project_path, total_tokens, estimated_cost, pricing_provenance, occurred_at, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens"
        if let interval {
            sql = "SELECT \(columns) FROM usage_ledger WHERE occurred_at >= ? AND occurred_at < ? ORDER BY occurred_at ASC"
            bindings = [.double(interval.start.timeIntervalSince1970), .double(interval.end.timeIntervalSince1970)]
        } else {
            sql = "SELECT \(columns) FROM usage_ledger ORDER BY occurred_at ASC"
            bindings = []
        }

        var task = [String: RankAccumulator]()
        var project = [String: RankAccumulator]()
        var model = [String: RankAccumulator]()
        var totalTokens: Int64 = 0
        var estimated: Decimal = 0
        var hasEstimated = false
        var unpriced: Int64 = 0
        var latest: Date?
        var currentSnapshotTokens: Int64 = 0
        var boundaryPendingTokens: Int64 = 0
        var legacyCurrentRateTokens: Int64 = 0

        try query(sql, bindings) { row in
            let threadID = row.string("thread_id") ?? "unknown"
            let modelName = row.string("model")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "未知模型"
            let projectPath = row.string("project_path")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "未知项目"
            let tokens = row.int64("total_tokens") ?? 0
            let cost = row.string("estimated_cost").flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
            let referenceCost = referenceRules[modelName.lowercased()].map { rule in
                rule.estimate(for: TokenBreakdown(
                    input: row.int64("input_tokens") ?? 0,
                    cachedInput: row.int64("cached_input_tokens") ?? 0,
                    cacheWriteInput: row.int64("cache_write_input_tokens") ?? 0,
                    output: row.int64("output_tokens") ?? 0,
                    reasoningOutput: row.int64("reasoning_output_tokens") ?? 0,
                    total: tokens))
            }
            let evidence = PricingEvidence(rawValue: row.string("pricing_provenance") ?? "unpriced") ?? .unpriced
            let occurredAt = row.double("occurred_at").map(Date.init(timeIntervalSince1970:))
            let projectTitle = projectPath == "未知项目" ? projectPath : URL(fileURLWithPath: projectPath).lastPathComponent
            let resolvedTitle = threadTitles[threadID]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let taskDetail = projectTitle == "未知项目"
                ? modelName
                : "项目：\(projectTitle) · \(modelName)"
            totalTokens += tokens
            if let cost { estimated += cost; hasEstimated = true } else { unpriced += tokens }
            switch evidence {
            case .currentSnapshot: currentSnapshotTokens += tokens
            case .boundaryPending: boundaryPendingTokens += tokens
            case .legacyCurrentRate: legacyCurrentRateTokens += tokens
            case .unpriced: break
            }
            if let occurredAt, latest.map({ occurredAt > $0 }) ?? true { latest = occurredAt }

            // A missing Codex task title identifies an unlabelled background
            // session. Keep its actual usage in totals and model aggregation,
            // but do not present it as a user project in the task ranking.
            if let resolvedTitle {
                accumulate(&task, key: threadID, title: resolvedTitle, detail: taskDetail, tokens: tokens, cost: cost, referenceCost: referenceCost)
            }
            accumulate(&project, key: projectPath, title: projectTitle, detail: "项目目录", tokens: tokens, cost: cost, referenceCost: referenceCost)
            accumulate(&model, key: modelName, title: modelName, detail: "模型", tokens: tokens, cost: cost, referenceCost: referenceCost)
        }

        return TaskUsageReport(
            totalTokens: totalTokens,
            estimatedCost: hasEstimated ? estimated : nil,
            unpricedTokens: unpriced,
            taskRows: rankRows(from: task, reference: referenceSnapshot),
            projectRows: rankRows(from: project, reference: referenceSnapshot),
            modelRows: rankRows(from: model, reference: referenceSnapshot),
            latestEventAt: latest,
            localUpdatedAt: Date(),
            pricingEvidence: PricingEvidenceSummary(
                currentSnapshotTokens: currentSnapshotTokens,
                boundaryPendingTokens: boundaryPendingTokens,
                legacyCurrentRateTokens: legacyCurrentRateTokens,
                unpricedTokens: unpriced
            )
        )
    }

    func savePricingObservation(_ observation: PricingRateObservation) throws -> PricingRateObservationTransition {
        var prior: (observedAt: Date, confirmedMultiplier: Decimal?)?
        try query("SELECT captured_at, selected_multiplier FROM pricing_rate_observations ORDER BY captured_at DESC LIMIT 1", []) { row in
            guard let observedAt = row.double("captured_at").map(Date.init(timeIntervalSince1970:)) else { return }
            prior = (
                observedAt,
                row.string("selected_multiplier").flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
            )
        }
        let multipliers = observation.multipliers.map(decimalText).joined(separator: ",")
        try run(
            "INSERT INTO pricing_rate_observations(captured_at, multipliers, selected_multiplier, source) VALUES (?, ?, ?, ?) ON CONFLICT(captured_at) DO UPDATE SET multipliers=excluded.multipliers, selected_multiplier=excluded.selected_multiplier, source=excluded.source",
            [.double(observation.capturedAt.timeIntervalSince1970), .text(multipliers), observation.confirmedMultiplier.map { .text(decimalText($0)) } ?? .null, .text(observation.source)]
        )
        return PricingRateObservationTransition(
            observation: observation,
            priorObservedAt: prior?.observedAt,
            priorConfirmedMultiplier: prior?.confirmedMultiplier
        )
    }

    func savePricingRules(
        _ rules: [ModelPricingRule],
        rateTransition: PricingRateObservationTransition? = nil
    ) throws -> PricingSnapshotTransition {
        guard let first = rules.first else { throw StoreError.invalidPricingSnapshot }
        var previous: (version: String, observedAt: Date)?
        try query(
            "SELECT version, last_observed_at FROM pricing_snapshots ORDER BY last_observed_at DESC LIMIT 1",
            []
        ) { row in
            guard let version = row.string("version"),
                  let observedAt = row.double("last_observed_at").map(Date.init(timeIntervalSince1970:)) else { return }
            previous = (version, observedAt)
        }
        let previousRules = try previous.map { try loadPricingRules(version: $0.version) } ?? []
        let changedModelNames = changedModelNames(from: previousRules, to: rules)
        let hasRateBoundary = rateTransition?.requiresBoundary ?? false
        try execute("BEGIN IMMEDIATE")
        do {
            try run(
                "INSERT INTO pricing_snapshots(version, first_observed_at, last_observed_at, source) VALUES (?, ?, ?, ?) ON CONFLICT(version) DO UPDATE SET last_observed_at=excluded.last_observed_at",
                [.text(first.version), .double(first.capturedAt.timeIntervalSince1970), .double(first.capturedAt.timeIntervalSince1970), .text("available-channels")]
            )
            // A price version may reappear after a temporary directory change.
            // Keep one immutable rule set per version instead of appending the
            // same rules every time that version becomes current again.
            if try !hasStoredPricingRules(version: first.version) {
                for rule in rules {
                    try run(
                        "INSERT INTO pricing_rules(model, input_price, cache_read_price, cache_write_price, output_price, account_multiplier, source_multiplier, captured_at, version) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        [.text(rule.model), .text(decimalText(rule.inputPricePerToken)), .text(decimalText(rule.cacheReadPricePerToken)), .text(decimalText(rule.cacheWritePricePerToken)), .text(decimalText(rule.outputPricePerToken)), .text(decimalText(rule.accountMultiplier)), rule.sourceMultiplier.map { .text(decimalText($0)) } ?? .null, .double(rule.capturedAt.timeIntervalSince1970), .text(rule.version)]
                    )
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        return PricingSnapshotTransition(
            version: first.version,
            capturedAt: first.capturedAt,
            priorObservedAt: rateTransition?.priorObservedAt ?? previous?.observedAt,
            hasRateBoundary: hasRateBoundary,
            changedModelNames: changedModelNames
        )
    }

    // A mixed or absent group-rate result must not be assigned to a task.
    // Keep unresolved events in the observed interval visible as a boundary.
    func markPricingBoundaryPending(for transition: PricingRateObservationTransition) throws -> Int {
        guard let priorObservedAt = transition.priorObservedAt else { return 0 }
        try run(
            "UPDATE usage_ledger SET pricing_provenance = ? WHERE estimated_cost IS NULL AND pricing_provenance = ? AND occurred_at >= ? AND occurred_at < ?",
            [.text(PricingEvidence.boundaryPending.rawValue), .text(PricingEvidence.unpriced.rawValue), .double(priorObservedAt.timeIntervalSince1970), .double(transition.observation.capturedAt.timeIntervalSince1970)]
        )
        return Int(sqlite3_changes(database))
    }

    // Pricing is written once for records that have not yet been priced. It never overwrites a ledger value.
    // When the remote price changes between observations, the affected gap stays
    // explicitly pending instead of being silently backfilled at either rate.
    func priceUnpricedLedger(with rules: [ModelPricingRule], transition: PricingSnapshotTransition, restrictedTo interval: DateInterval? = nil) throws -> Int {
        let byModel = Dictionary(uniqueKeysWithValues: rules.map { ($0.model.lowercased(), $0) })
        var updated = 0
        let sql: String
        let bindings: [SQLiteValue]
        if let interval {
            sql = "SELECT event_id, model, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens, occurred_at FROM usage_ledger WHERE estimated_cost IS NULL AND pricing_provenance = 'unpriced' AND occurred_at >= ? AND occurred_at < ?"
            bindings = [.double(interval.start.timeIntervalSince1970), .double(interval.end.timeIntervalSince1970)]
        } else {
            sql = "SELECT event_id, model, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens, occurred_at FROM usage_ledger WHERE estimated_cost IS NULL AND pricing_provenance = 'unpriced'"
            bindings = []
        }
        try query(sql, bindings) { row in
            guard let eventID = row.string("event_id"),
                  let rawModel = row.string("model"),
                  let rule = byModel[rawModel.lowercased()] else { return }
            let usage = TokenBreakdown(
                input: row.int64("input_tokens") ?? 0,
                cachedInput: row.int64("cached_input_tokens") ?? 0,
                cacheWriteInput: row.int64("cache_write_input_tokens") ?? 0,
                output: row.int64("output_tokens") ?? 0,
                reasoningOutput: row.int64("reasoning_output_tokens") ?? 0,
                total: row.int64("total_tokens") ?? 0
            )
            let occurredAt = row.double("occurred_at").map(Date.init(timeIntervalSince1970:)) ?? transition.capturedAt
            let evidence: PricingEvidence
            if transition.requiresBoundary(for: rawModel),
               let priorObservedAt = transition.priorObservedAt,
               occurredAt >= priorObservedAt,
               occurredAt < transition.capturedAt {
                evidence = .boundaryPending
            } else if transition.priorObservedAt == nil, occurredAt < transition.capturedAt {
                evidence = .legacyCurrentRate
            } else {
                evidence = .currentSnapshot
            }
            if evidence == .boundaryPending {
                // The rate changed between observations. Preserve the task
                // tokens, but do not manufacture a precise local amount.
                try run(
                    "UPDATE usage_ledger SET pricing_provenance = ? WHERE event_id = ? AND estimated_cost IS NULL",
                    [.text(evidence.rawValue), .text(eventID)]
                )
            } else {
                try run(
                    "UPDATE usage_ledger SET estimated_cost = ?, pricing_version = ?, pricing_provenance = ? WHERE event_id = ? AND estimated_cost IS NULL",
                    [.text(decimalText(rule.estimate(for: usage))), .text(rule.version), .text(evidence.rawValue), .text(eventID)]
                )
            }
            updated += Int(sqlite3_changes(database))
        }
        return updated
    }

    // Convenience entry point retained for isolated callers and tests. Product
    // refreshes save the transition first so they can preserve a rate-change
    // boundary rather than treating it as a fresh snapshot.
    func priceUnpricedLedger(with rules: [ModelPricingRule]) throws -> Int {
        let transition = try savePricingRules(rules)
        return try priceUnpricedLedger(with: rules, transition: transition)
    }

    // A channel-directory change can add or remove unrelated models without
    // changing the active model's price or the account multiplier. Recover
    // only boundaries that have identical adjacent rate observations and an
    // identical per-model price schedule on both sides.
    func repairSnapshotOnlyBoundaries() throws -> Int {
        struct PendingEvent {
            let eventID: String
            let model: String
            let occurredAt: Date
            let usage: TokenBreakdown
        }

        var pending = [PendingEvent]()
        try query(
            "SELECT event_id, model, occurred_at, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens FROM usage_ledger WHERE estimated_cost IS NULL AND pricing_provenance = ?",
            [.text(PricingEvidence.boundaryPending.rawValue)]
        ) { row in
            guard let eventID = row.string("event_id"),
                  let model = row.string("model"),
                  let occurredAt = row.double("occurred_at").map(Date.init(timeIntervalSince1970:)) else { return }
            pending.append(PendingEvent(
                eventID: eventID,
                model: model,
                occurredAt: occurredAt,
                usage: TokenBreakdown(
                    input: row.int64("input_tokens") ?? 0,
                    cachedInput: row.int64("cached_input_tokens") ?? 0,
                    cacheWriteInput: row.int64("cache_write_input_tokens") ?? 0,
                    output: row.int64("output_tokens") ?? 0,
                    reasoningOutput: row.int64("reasoning_output_tokens") ?? 0,
                    total: row.int64("total_tokens") ?? 0
                )
            ))
        }
        guard !pending.isEmpty else { return 0 }

        var repaired = 0
        try execute("BEGIN IMMEDIATE")
        do {
            for event in pending {
                guard let rateBefore = try rateObservation(before: event.occurredAt),
                      let rateAfter = try rateObservation(after: event.occurredAt),
                      rateBefore == rateAfter,
                      let pricingBefore = try storedPricingRule(for: event.model, before: event.occurredAt),
                      let pricingAfter = try storedPricingRule(for: event.model, after: event.occurredAt),
                      sameSchedule(pricingBefore, pricingAfter) else { continue }
                try run(
                    "UPDATE usage_ledger SET estimated_cost = ?, pricing_version = ?, pricing_provenance = ? WHERE event_id = ? AND estimated_cost IS NULL AND pricing_provenance = ?",
                    [
                        .text(decimalText(pricingAfter.estimate(for: event.usage))),
                        .text(pricingAfter.version),
                        .text(PricingEvidence.currentSnapshot.rawValue),
                        .text(event.eventID),
                        .text(PricingEvidence.boundaryPending.rawValue)
                    ]
                )
                repaired += Int(sqlite3_changes(database))
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        return repaired
    }

    // Only this unreleased v1 implementation divided already per-token prices
    // by one million. Repricing preserves the original token events and price
    // snapshot while correcting that known formula defect once.
    func correctPreReleasePerMillionPricing(with rules: [ModelPricingRule]) throws -> Int {
        let byModel = Dictionary(uniqueKeysWithValues: rules.map { ($0.model.lowercased(), $0) })
        var updated = 0
        try query("SELECT event_id, model, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens FROM usage_ledger WHERE pricing_version LIKE 'pricing-v1-%'", []) { row in
            guard let eventID = row.string("event_id"),
                  let rawModel = row.string("model"),
                  let rule = byModel[rawModel.lowercased()] else { return }
            let usage = TokenBreakdown(
                input: row.int64("input_tokens") ?? 0,
                cachedInput: row.int64("cached_input_tokens") ?? 0,
                cacheWriteInput: row.int64("cache_write_input_tokens") ?? 0,
                output: row.int64("output_tokens") ?? 0,
                reasoningOutput: row.int64("reasoning_output_tokens") ?? 0,
                total: row.int64("total_tokens") ?? 0
            )
            try run("UPDATE usage_ledger SET estimated_cost = ?, pricing_version = ?, pricing_provenance = ? WHERE event_id = ? AND pricing_version LIKE 'pricing-v1-%'", [.text(decimalText(rule.estimate(for: usage))), .text(rule.version), .text(PricingEvidence.legacyCurrentRate.rawValue), .text(eventID)])
            updated += Int(sqlite3_changes(database))
        }
        return updated
    }

    func saveCalibration(_ calibration: BillingCalibration, for range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws {
        try saveCalibration(calibration, for: .preset(range), now: now, calendar: calendar)
    }

    func saveCalibration(_ calibration: BillingCalibration, for selection: TaskUsageSelection, now: Date = Date(), calendar: Calendar = .current) throws {
        let interval = selection.interval(now: now, calendar: calendar)
        let start = interval?.start.timeIntervalSince1970 ?? 0
        let end = interval?.end.timeIntervalSince1970 ?? 0
        try run(
            "INSERT INTO billing_calibrations(range_id, range_start, range_end, actual_cost, actual_tokens, updated_at, key_name, rate_multiplier, rate_status, rate_observed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(range_id, range_start, range_end) DO UPDATE SET actual_cost=excluded.actual_cost, actual_tokens=excluded.actual_tokens, updated_at=excluded.updated_at, key_name=excluded.key_name, rate_multiplier=excluded.rate_multiplier, rate_status=excluded.rate_status, rate_observed_at=excluded.rate_observed_at",
            [.text(selection.cacheID), .double(start), .double(end), .text(decimalText(calibration.actualCost)), calibration.actualTokens.map(SQLiteValue.int) ?? .null, .double(calibration.updatedAt.timeIntervalSince1970), .text(calibration.keyName), calibration.rateEvidence.multiplier.map { .text(decimalText($0)) } ?? .null, .text(calibration.rateEvidence.verification.rawValue), .double(calibration.rateEvidence.observedAt.timeIntervalSince1970)]
        )
    }

    func calibration(for range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws -> BillingCalibration? {
        try calibration(for: .preset(range), now: now, calendar: calendar)
    }

    func calibration(for selection: TaskUsageSelection, now: Date = Date(), calendar: Calendar = .current) throws -> BillingCalibration? {
        let interval = selection.interval(now: now, calendar: calendar)
        let start = interval?.start.timeIntervalSince1970 ?? 0
        let end = interval?.end.timeIntervalSince1970 ?? 0
        var result: BillingCalibration?
        try query(
            "SELECT actual_cost, actual_tokens, updated_at, key_name, rate_multiplier, rate_status, rate_observed_at FROM billing_calibrations WHERE range_id = ? AND range_start = ? AND range_end = ?",
            [.text(selection.cacheID), .double(start), .double(end)]
        ) { row in
            guard let rawCost = row.string("actual_cost"),
                  let cost = Decimal(string: rawCost, locale: Locale(identifier: "en_US_POSIX")),
                  let updatedAt = row.double("updated_at").map(Date.init(timeIntervalSince1970:)),
                  let keyName = row.string("key_name") else { return }
            let verification = row.string("rate_status").flatMap(BillingRateVerification.init(rawValue:)) ?? .unavailable
            let evidence = BillingRateEvidence(
                multiplier: decimal(row.string("rate_multiplier")),
                verification: verification,
                observedAt: row.double("rate_observed_at").map(Date.init(timeIntervalSince1970:)) ?? updatedAt
            )
            result = BillingCalibration(actualCost: cost, actualTokens: row.int64("actual_tokens"), updatedAt: updatedAt, keyName: keyName, rateEvidence: evidence)
        }
        return result
    }

    private func apply(
        snapshot: CodexUsageSnapshot,
        highWaterCache: inout [String: TokenBreakdown],
        contextCache: inout [String: (model: String, projectPath: String)],
        preservedPricing: [String: PreservedPricing]
    ) throws -> Bool {
        let prior = try highWaterCache[snapshot.threadID] ?? loadHighWater(snapshot.threadID)
        highWaterCache[snapshot.threadID] = prior
        guard let delta = snapshot.threadUsage.delta(from: prior), delta.total > 0 else { return false }
        let context = try contextCache[snapshot.threadID] ?? loadContext(snapshot.threadID)
        contextCache[snapshot.threadID] = context
        let model = context?.model ?? "未知模型"
        let projectPath = context?.projectPath ?? "未知项目"
        let eventID = CodexSessionReader.eventID(for: snapshot)
        let preserved = preservedPricing[eventID]
        try run(
            "INSERT OR IGNORE INTO usage_ledger(event_id, thread_id, turn_id, response_id, model, project_path, occurred_at, source_path, source_ordinal, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens, estimated_cost, pricing_version) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [.text(eventID), .text(snapshot.threadID), .text(snapshot.turnID), .text(snapshot.responseID), .text(model), .text(projectPath), .double(snapshot.timestamp.timeIntervalSince1970), .text(snapshot.sourcePath), .int(snapshot.ordinal), .int(delta.input), .int(delta.cachedInput), .int(delta.cacheWriteInput), .int(delta.output), .int(delta.reasoningOutput), .int(delta.total), preserved.map { .text($0.cost) } ?? .null, preserved.map { .text($0.version) } ?? .null]
        )
        guard sqlite3_changes(database) == 1 else { return false }
        try saveHighWater(snapshot.threadUsage, threadID: snapshot.threadID)
        highWaterCache[snapshot.threadID] = snapshot.threadUsage
        return true
    }

    private func createSchema() throws {
        try execute("CREATE TABLE IF NOT EXISTS session_files(path TEXT PRIMARY KEY, scan_offset INTEGER NOT NULL DEFAULT 0, thread_id TEXT)")
        try? execute("ALTER TABLE session_files ADD COLUMN thread_id TEXT")
        try execute("CREATE TABLE IF NOT EXISTS thread_context(thread_id TEXT PRIMARY KEY, model TEXT NOT NULL, project_path TEXT NOT NULL, ordinal INTEGER NOT NULL, updated_at REAL NOT NULL DEFAULT 0)")
        // Earlier ledgers compared per-file ordinals, which are not stable
        // across archived and active rollout files.
        try? execute("ALTER TABLE thread_context ADD COLUMN updated_at REAL NOT NULL DEFAULT 0")
        try execute("CREATE TABLE IF NOT EXISTS thread_titles(thread_id TEXT PRIMARY KEY, title TEXT NOT NULL, updated_at REAL NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS thread_high_water(thread_id TEXT PRIMARY KEY, input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL, cache_write_input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL, reasoning_output_tokens INTEGER NOT NULL, total_tokens INTEGER NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS usage_ledger(event_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, turn_id TEXT NOT NULL, response_id TEXT NOT NULL, model TEXT NOT NULL, project_path TEXT NOT NULL, occurred_at REAL NOT NULL, source_path TEXT NOT NULL, source_ordinal INTEGER NOT NULL, input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL, cache_write_input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL, reasoning_output_tokens INTEGER NOT NULL, total_tokens INTEGER NOT NULL, estimated_cost TEXT, pricing_version TEXT, pricing_provenance TEXT NOT NULL DEFAULT 'unpriced')")
        try? execute("ALTER TABLE usage_ledger ADD COLUMN pricing_provenance TEXT NOT NULL DEFAULT 'unpriced'")
        try run("UPDATE usage_ledger SET pricing_provenance = ? WHERE estimated_cost IS NOT NULL AND pricing_provenance = ?", [.text(PricingEvidence.legacyCurrentRate.rawValue), .text(PricingEvidence.unpriced.rawValue)])
        try execute("CREATE INDEX IF NOT EXISTS usage_ledger_time ON usage_ledger(occurred_at)")
        try execute("CREATE INDEX IF NOT EXISTS usage_ledger_thread ON usage_ledger(thread_id)")
        try execute("CREATE TABLE IF NOT EXISTS pricing_rules(id INTEGER PRIMARY KEY AUTOINCREMENT, model TEXT NOT NULL, input_price TEXT NOT NULL, cache_read_price TEXT NOT NULL, cache_write_price TEXT NOT NULL, output_price TEXT NOT NULL, account_multiplier TEXT NOT NULL, source_multiplier TEXT, captured_at REAL NOT NULL, version TEXT NOT NULL)")
        // Existing local development databases may predate the source multiplier.
        try? execute("ALTER TABLE pricing_rules ADD COLUMN source_multiplier TEXT")
        try execute("CREATE TABLE IF NOT EXISTS pricing_snapshots(version TEXT PRIMARY KEY, first_observed_at REAL NOT NULL, last_observed_at REAL NOT NULL, source TEXT NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS pricing_rate_observations(captured_at REAL PRIMARY KEY, multipliers TEXT NOT NULL, selected_multiplier TEXT, source TEXT NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS billing_calibrations(range_id TEXT NOT NULL, range_start REAL NOT NULL, range_end REAL NOT NULL, actual_cost TEXT NOT NULL, actual_tokens INTEGER, updated_at REAL NOT NULL, key_name TEXT NOT NULL, rate_multiplier TEXT, rate_status TEXT, rate_observed_at REAL, PRIMARY KEY(range_id, range_start, range_end))")
        try? execute("ALTER TABLE billing_calibrations ADD COLUMN rate_multiplier TEXT")
        try? execute("ALTER TABLE billing_calibrations ADD COLUMN rate_status TEXT")
        try? execute("ALTER TABLE billing_calibrations ADD COLUMN rate_observed_at REAL")
        try execute("CREATE TABLE IF NOT EXISTS ledger_metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS rebuild_pricing_cache(event_id TEXT PRIMARY KEY, estimated_cost TEXT NOT NULL, pricing_version TEXT NOT NULL)")
    }

    private func changedModelNames(from previous: [ModelPricingRule], to current: [ModelPricingRule]) -> Set<String> {
        let previousByModel = rulesByNormalizedModel(previous)
        let currentByModel = rulesByNormalizedModel(current)
        var changed = Set<String>()
        for (model, rule) in currentByModel {
            guard let prior = previousByModel[model] else { continue }
            if !sameSchedule(prior, rule) {
                changed.insert(model)
            }
        }
        return changed
    }

    private func loadPricingRules(version: String) throws -> [ModelPricingRule] {
        var rules = [ModelPricingRule]()
        try query(
            "SELECT model, input_price, cache_read_price, cache_write_price, output_price, account_multiplier, source_multiplier, captured_at, version FROM pricing_rules WHERE version = ? ORDER BY captured_at DESC, id DESC",
            [.text(version)]
        ) { row in
            guard let model = row.string("model"),
                  let input = decimal(row.string("input_price")),
                  let cacheRead = decimal(row.string("cache_read_price")),
                  let cacheWrite = decimal(row.string("cache_write_price")),
                  let output = decimal(row.string("output_price")),
                  let multiplier = decimal(row.string("account_multiplier")),
                  let capturedAt = row.double("captured_at").map(Date.init(timeIntervalSince1970:)),
                  let storedVersion = row.string("version") else { return }
            rules.append(ModelPricingRule(
                id: nil,
                model: model,
                inputPricePerToken: input,
                cacheReadPricePerToken: cacheRead,
                cacheWritePricePerToken: cacheWrite,
                outputPricePerToken: output,
                accountMultiplier: multiplier,
                sourceMultiplier: decimal(row.string("source_multiplier")),
                capturedAt: capturedAt,
                version: storedVersion
            ))
        }
        return Array(rulesByNormalizedModel(rules).values)
    }

    private func hasStoredPricingRules(version: String) throws -> Bool {
        var exists = false
        try query(
            "SELECT 1 AS exists_flag FROM pricing_rules WHERE version = ? LIMIT 1",
            [.text(version)]
        ) { _ in
            exists = true
        }
        return exists
    }

    private func rulesByNormalizedModel(_ rules: [ModelPricingRule]) -> [String: ModelPricingRule] {
        var result = [String: ModelPricingRule]()
        for rule in rules {
            let model = rule.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !model.isEmpty else { continue }
            guard let current = result[model] else {
                result[model] = rule
                continue
            }
            if rule.capturedAt > current.capturedAt {
                result[model] = rule
            }
        }
        return result
    }

    private func rateObservation(before date: Date) throws -> Decimal? {
        try rateObservation(
            "SELECT selected_multiplier FROM pricing_rate_observations WHERE captured_at <= ? ORDER BY captured_at DESC LIMIT 1",
            date: date
        )
    }

    private func rateObservation(after date: Date) throws -> Decimal? {
        try rateObservation(
            "SELECT selected_multiplier FROM pricing_rate_observations WHERE captured_at >= ? ORDER BY captured_at ASC LIMIT 1",
            date: date
        )
    }

    private func rateObservation(_ sql: String, date: Date) throws -> Decimal? {
        var result: Decimal?
        try query(sql, [.double(date.timeIntervalSince1970)]) { row in
            result = decimal(row.string("selected_multiplier"))
        }
        return result
    }

    private func storedPricingRule(for model: String, before date: Date) throws -> StoredPricingRule? {
        try storedPricingRule(
            "SELECT model, input_price, cache_read_price, cache_write_price, output_price, account_multiplier, version FROM pricing_rules WHERE lower(model) = lower(?) AND captured_at <= ? ORDER BY captured_at DESC LIMIT 1",
            model: model,
            date: date
        )
    }

    private func storedPricingRule(for model: String, after date: Date) throws -> StoredPricingRule? {
        try storedPricingRule(
            "SELECT model, input_price, cache_read_price, cache_write_price, output_price, account_multiplier, version FROM pricing_rules WHERE lower(model) = lower(?) AND captured_at >= ? ORDER BY captured_at ASC LIMIT 1",
            model: model,
            date: date
        )
    }

    private func storedPricingRule(_ sql: String, model: String, date: Date) throws -> StoredPricingRule? {
        var result: StoredPricingRule?
        try query(sql, [.text(model), .double(date.timeIntervalSince1970)]) { row in
            guard let storedModel = row.string("model"),
                  let input = decimal(row.string("input_price")),
                  let cacheRead = decimal(row.string("cache_read_price")),
                  let cacheWrite = decimal(row.string("cache_write_price")),
                  let output = decimal(row.string("output_price")),
                  let multiplier = decimal(row.string("account_multiplier")),
                  let version = row.string("version") else { return }
            result = StoredPricingRule(
                model: storedModel,
                inputPricePerToken: input,
                cacheReadPricePerToken: cacheRead,
                cacheWritePricePerToken: cacheWrite,
                outputPricePerToken: output,
                accountMultiplier: multiplier,
                version: version
            )
        }
        return result
    }

    private func sameSchedule(_ lhs: ModelPricingRule, _ rhs: ModelPricingRule) -> Bool {
        lhs.inputPricePerToken == rhs.inputPricePerToken
            && lhs.cacheReadPricePerToken == rhs.cacheReadPricePerToken
            && lhs.cacheWritePricePerToken == rhs.cacheWritePricePerToken
            && lhs.outputPricePerToken == rhs.outputPricePerToken
            && lhs.accountMultiplier == rhs.accountMultiplier
    }

    private func sameSchedule(_ lhs: StoredPricingRule, _ rhs: StoredPricingRule) -> Bool {
        lhs.inputPricePerToken == rhs.inputPricePerToken
            && lhs.cacheReadPricePerToken == rhs.cacheReadPricePerToken
            && lhs.cacheWritePricePerToken == rhs.cacheWritePricePerToken
            && lhs.outputPricePerToken == rhs.outputPricePerToken
            && lhs.accountMultiplier == rhs.accountMultiplier
    }

    private func decimal(_ raw: String?) -> Decimal? {
        raw.flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
    }

    private func saveContext(_ context: CodexThreadContext) throws {
        try run(
            "INSERT INTO thread_context(thread_id, model, project_path, ordinal, updated_at) VALUES (?, ?, ?, ?, ?) ON CONFLICT(thread_id) DO UPDATE SET model=excluded.model, project_path=excluded.project_path, ordinal=excluded.ordinal, updated_at=excluded.updated_at WHERE excluded.updated_at >= thread_context.updated_at",
            [.text(context.threadID), .text(context.model), .text(context.projectPath), .int(context.ordinal), .double(context.timestamp.timeIntervalSince1970)]
        )
    }

    private func syncThreadTitlesFromIndex() throws {
        let titles = CodexTaskTitleIndex.load(from: titleIndexURL)
        guard !titles.isEmpty else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            let now = Date().timeIntervalSince1970
            for (threadID, title) in titles {
                try run(
                    "INSERT INTO thread_titles(thread_id, title, updated_at) VALUES (?, ?, ?) ON CONFLICT(thread_id) DO UPDATE SET title=excluded.title, updated_at=excluded.updated_at",
                    [.text(threadID), .text(title), .double(now)]
                )
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func loadThreadTitles() throws -> [String: String] {
        var titles = [String: String]()
        try query("SELECT thread_id, title FROM thread_titles", []) { row in
            if let threadID = row.string("thread_id"), let title = row.string("title") {
                titles[threadID] = title
            }
        }
        return titles
    }

    private func loadContext(_ threadID: String) throws -> (model: String, projectPath: String)? {
        var result: (String, String)?
        try query("SELECT model, project_path FROM thread_context WHERE thread_id = ?", [.text(threadID)]) { row in
            if let model = row.string("model"), let projectPath = row.string("project_path") { result = (model, projectPath) }
        }
        return result.map { (model: $0.0, projectPath: $0.1) }
    }

    private func loadHighWater(_ threadID: String) throws -> TokenBreakdown {
        var result = TokenBreakdown.zero
        try query("SELECT input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens FROM thread_high_water WHERE thread_id = ?", [.text(threadID)]) { row in
            result = TokenBreakdown(input: row.int64("input_tokens") ?? 0, cachedInput: row.int64("cached_input_tokens") ?? 0, cacheWriteInput: row.int64("cache_write_input_tokens") ?? 0, output: row.int64("output_tokens") ?? 0, reasoningOutput: row.int64("reasoning_output_tokens") ?? 0, total: row.int64("total_tokens") ?? 0)
        }
        return result
    }

    private func saveHighWater(_ usage: TokenBreakdown, threadID: String) throws {
        try run("INSERT INTO thread_high_water(thread_id, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(thread_id) DO UPDATE SET input_tokens=excluded.input_tokens, cached_input_tokens=excluded.cached_input_tokens, cache_write_input_tokens=excluded.cache_write_input_tokens, output_tokens=excluded.output_tokens, reasoning_output_tokens=excluded.reasoning_output_tokens, total_tokens=excluded.total_tokens", [.text(threadID), .int(usage.input), .int(usage.cachedInput), .int(usage.cacheWriteInput), .int(usage.output), .int(usage.reasoningOutput), .int(usage.total)])
    }

    private func rebuildDerivedLedgerForArchivedSessionSupportIfNeeded() throws {
        var version: String?
        try query("SELECT value FROM ledger_metadata WHERE key = ?", [.text("scan_schema")]) { row in
            version = row.string("value")
        }
        guard version != Self.ledgerScanSchemaVersion else { return }

        try execute("BEGIN IMMEDIATE")
        do {
            try execute("INSERT OR REPLACE INTO rebuild_pricing_cache(event_id, estimated_cost, pricing_version) SELECT event_id, estimated_cost, pricing_version FROM usage_ledger WHERE estimated_cost IS NOT NULL AND pricing_version IS NOT NULL")
            try execute("DELETE FROM usage_ledger")
            try execute("DELETE FROM thread_context")
            try execute("DELETE FROM thread_high_water")
            try execute("DELETE FROM session_files")
            try run(
                "INSERT INTO ledger_metadata(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                [.text("scan_schema"), .text(Self.ledgerScanSchemaVersion)]
            )
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func loadRebuildPricingCache() throws -> [String: PreservedPricing] {
        var cache = [String: PreservedPricing]()
        try query("SELECT event_id, estimated_cost, pricing_version FROM rebuild_pricing_cache", []) { row in
            guard let eventID = row.string("event_id"),
                  let cost = row.string("estimated_cost"),
                  let version = row.string("pricing_version") else { return }
            cache[eventID] = PreservedPricing(cost: cost, version: version)
        }
        return cache
    }

    private func clearRebuildPricingCache() throws {
        try execute("DELETE FROM rebuild_pricing_cache")
    }

    private func sessionFiles(in rootURLs: [URL]) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        var files: [URL] = []
        for rootURL in rootURLs {
            try Task.checkCancellation()
            guard let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator {
                try Task.checkCancellation()
                if url.lastPathComponent.hasPrefix("rollout-"), url.pathExtension == "jsonl" { files.append(url) }
            }
        }
        let distinct = Dictionary(uniqueKeysWithValues: files.map { ($0.standardizedFileURL.path, $0) })
        return distinct.values.sorted {
            $0.lastPathComponent == $1.lastPathComponent
                ? $0.path < $1.path
                : $0.lastPathComponent < $1.lastPathComponent
        }
    }

    // A pre-release reader accepted only whole-second timestamps and wrote the
    // fallback epoch. Re-read only those stable event IDs to preserve their
    // original token deltas, pricing snapshots, calibrations, and scan offsets.
    private func repairLegacyEpochTimestampsIfNeeded(using files: [URL]) throws {
        var invalidEventIDs = Set<String>()
        try query(
            "SELECT event_id FROM usage_ledger WHERE occurred_at < ?",
            [.double(Self.earliestValidEventTime.timeIntervalSince1970)]
        ) { row in
            if let eventID = row.string("event_id") { invalidEventIDs.insert(eventID) }
        }
        guard !invalidEventIDs.isEmpty else { return }

        var repairedTimestamps = [String: Date]()
        for file in files where repairedTimestamps.count < invalidEventIDs.count {
            let result = try reader.scan(url: file, fromOffset: 0)
            for event in result.events {
                guard case .snapshot(let snapshot) = event else { continue }
                let eventID = CodexSessionReader.eventID(for: snapshot)
                if invalidEventIDs.contains(eventID) {
                    repairedTimestamps[eventID] = snapshot.timestamp
                }
            }
        }
        guard !repairedTimestamps.isEmpty else { return }

        try execute("BEGIN IMMEDIATE")
        do {
            for (eventID, timestamp) in repairedTimestamps {
                try run(
                    "UPDATE usage_ledger SET occurred_at = ? WHERE event_id = ? AND occurred_at < ?",
                    [.double(timestamp.timeIntervalSince1970), .text(eventID), .double(Self.earliestValidEventTime.timeIntervalSince1970)]
                )
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func threadID(for event: CodexSessionEvent) -> String {
        switch event {
        case .context(let context): return context.threadID
        case .snapshot(let snapshot): return snapshot.threadID
        }
    }

    private func storedFileState(for path: String) throws -> SessionFileState {
        var state = SessionFileState(offset: 0, threadID: nil)
        try query("SELECT scan_offset, thread_id FROM session_files WHERE path = ?", [.text(path)]) { row in
            state = SessionFileState(
                offset: UInt64(max(0, row.int64("scan_offset") ?? 0)),
                threadID: row.string("thread_id")
            )
        }
        return state
    }

    private func saveFileState(offset: UInt64, threadID: String?, for path: String) throws {
        try run(
            "INSERT INTO session_files(path, scan_offset, thread_id) VALUES (?, ?, ?) ON CONFLICT(path) DO UPDATE SET scan_offset=excluded.scan_offset, thread_id=COALESCE(excluded.thread_id, session_files.thread_id)",
            [.text(path), .int(Int64(offset)), threadID.map(SQLiteValue.text) ?? .null]
        )
    }

    private struct ReferenceSnapshot {
        let rules: [ModelPricingRule]
        let observedAt: Date
    }

    private func latestReferenceSnapshot() throws -> ReferenceSnapshot? {
        var latest: (version: String, observedAt: Date)?
        try query("SELECT version, last_observed_at FROM pricing_snapshots ORDER BY last_observed_at DESC LIMIT 1", []) { row in
            if let version = row.string("version"), let time = row.double("last_observed_at") {
                latest = (version, Date(timeIntervalSince1970: time))
            }
        }
        guard let latest else { return nil }
        var multiplier: Decimal?
        try query("SELECT selected_multiplier FROM pricing_rate_observations ORDER BY captured_at DESC LIMIT 1", []) { row in
            multiplier = decimal(row.string("selected_multiplier"))
        }
        let rules = try loadPricingRules(version: latest.version)
        guard let multiplier, !rules.isEmpty,
              rules.allSatisfy({ $0.accountMultiplier == multiplier }) else { return nil }
        return ReferenceSnapshot(rules: rules, observedAt: latest.observedAt)
    }

    private func accumulate(_ groups: inout [String: RankAccumulator], key: String, title: String, detail: String, tokens: Int64, cost: Decimal?, referenceCost: Decimal? = nil) {
        var value = groups[key] ?? RankAccumulator(title: title, detail: detail)
        value.absorb(title: title, detail: detail)
        value.tokens += tokens
        if let cost { value.cost += cost; value.hasCost = true } else { value.unpricedTokens += tokens }
        if let referenceCost { value.referenceCost += referenceCost; value.referenceTokens += tokens }
        groups[key] = value
    }

    private func rankRows(from groups: [String: RankAccumulator], reference: ReferenceSnapshot? = nil) -> [BillingRankRow] {
        groups.map { key, value in
            var row = BillingRankRow(id: key, title: value.title, detail: value.displayDetail, tokens: value.tokens, estimatedCost: value.hasCost ? value.cost : nil, unpricedTokens: value.unpricedTokens)
            if value.unpricedTokens > 0, value.referenceTokens > 0,
               let reference, let rule = reference.rules.first {
                row.currentPriceReference = CurrentPriceReference(
                    amount: value.referenceCost, coveredTokens: value.referenceTokens,
                    totalTokens: value.tokens, multiplier: rule.accountMultiplier,
                    version: rule.version, observedAt: reference.observedAt)
            }
            return row
        }.sorted {
            let lhs = $0.currentPriceReference?.amount ?? $0.estimatedCost ?? 0
            let rhs = $1.currentPriceReference?.amount ?? $1.estimatedCost ?? 0
            return lhs == rhs ? $0.tokens > $1.tokens : lhs > rhs
        }
    }

    private func decimalText(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).stringValue }

    private func execute(_ sql: String) throws { try run(sql, []) }

    private func run(_ sql: String, _ values: [SQLiteValue]) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement)
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw StoreError.sqlite(message: sqliteMessage) }
    }

    private func query(_ sql: String, _ values: [SQLiteValue], row: ([String: SQLiteValue]) throws -> Void) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement)
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw StoreError.sqlite(message: sqliteMessage) }
            var valuesByName: [String: SQLiteValue] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: valuesByName[name] = .int(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT: valuesByName[name] = .double(sqlite3_column_double(statement, index))
                case SQLITE_TEXT: valuesByName[name] = .text(String(cString: sqlite3_column_text(statement, index)))
                default: valuesByName[name] = .null
                }
            }
            try row(valuesByName)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw StoreError.sqlite(message: sqliteMessage) }
        return statement
    }

    private func bind(_ values: [SQLiteValue], to statement: OpaquePointer?) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .int(let value): result = sqlite3_bind_int64(statement, index, value)
            case .double(let value): result = sqlite3_bind_double(statement, index, value)
            case .text(let value): result = sqlite3_bind_text(statement, index, value, -1, sqliteTransient())
            case .null: result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw StoreError.sqlite(message: sqliteMessage) }
        }
    }

    private var sqliteMessage: String { database.map { String(cString: sqlite3_errmsg($0)) } ?? "database unavailable" }
}

private struct RankAccumulator {
    private(set) var title: String
    private var details: Set<String>
    var tokens: Int64 = 0
    var cost: Decimal = 0
    var hasCost = false
    var unpricedTokens: Int64 = 0
    var referenceCost: Decimal = 0
    var referenceTokens: Int64 = 0

    init(title: String, detail: String) {
        self.title = title
        details = [detail]
    }

    mutating func absorb(title: String, detail: String) {
        if title != "未知项目" {
            self.title = title
        }
        details.insert(detail)
    }

    var displayDetail: String {
        let knownModels = details.filter { $0 != "未知模型" }
        if knownModels.count == 1 { return knownModels.first ?? "未知模型" }
        if knownModels.count > 1 { return "多模型" }
        return details.first ?? "未知模型"
    }
}

private enum SQLiteValue {
    case int(Int64)
    case double(Double)
    case text(String)
    case null

    func string(_ key: String) -> String? {
        if case .text(let value) = self { return value }
        return nil
    }

    func int64(_ key: String) -> Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    func double(_ key: String) -> Double? {
        if case .double(let value) = self { return value }
        return nil
    }
}

private extension Dictionary where Key == String, Value == SQLiteValue {
    func string(_ key: String) -> String? { self[key]?.string(key) }
    func int64(_ key: String) -> Int64? { self[key]?.int64(key) }
    func double(_ key: String) -> Double? { self[key]?.double(key) }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private enum StoreError: Error {
    case openFailed
    case invalidPricingSnapshot
    case sqlite(message: String)
}

private func sqliteTransient() -> sqlite3_destructor_type {
    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
