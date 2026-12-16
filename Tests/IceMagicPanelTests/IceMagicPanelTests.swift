import XCTest
import SQLite3
@testable import IceMagicPanel

final class IceMagicPanelTests: XCTestCase {
    func testLocalCodexSessionSourcesIntegrationWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["ICEMAGIC_LOCAL_SESSION_SMOKE"] == "1" else {
            throw XCTSkip("Local session integration smoke test is opt-in")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-local-session-smoke-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let summary = try store.scanSessions()
        XCTAssertGreaterThan(summary.filesScanned, 0)
        XCTAssertGreaterThan(try store.report(for: .all).totalTokens, 0)
        XCTAssertGreaterThan(try store.report(for: .days30).totalTokens, try store.report(for: .days7).totalTokens)
    }

    func testSessionGenerationRejectsEarlierSession() {
        var generation = SessionGeneration()
        XCTAssertTrue(generation.isCurrent(0))

        let next = generation.advance()
        XCTAssertEqual(next, 1)
        XCTAssertFalse(generation.isCurrent(0))
        XCTAssertTrue(generation.isCurrent(1))
    }

    func testDetailUsageRangesUseCalendarTimezoneAndExpectedBoundaries() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 8, day: 28, hour: 17))!

        XCTAssertEqual(DetailUsageRange.last24Hours.requestRange(now: now, calendar: calendar).startDate, "2026-08-27")
        XCTAssertEqual(DetailUsageRange.last24Hours.requestRange(now: now, calendar: calendar).endDate, "2026-08-28")
        XCTAssertEqual(DetailUsageRange.yesterday.requestRange(now: now, calendar: calendar).startDate, "2026-08-26")
        XCTAssertEqual(DetailUsageRange.yesterday.requestRange(now: now, calendar: calendar).endDate, "2026-08-27")
        XCTAssertEqual(DetailUsageRange.days7.requestRange(now: now, calendar: calendar).startDate, "2026-08-22")
        XCTAssertEqual(DetailUsageRange.days30.requestRange(now: now, calendar: calendar).startDate, "2026-07-30")
        XCTAssertEqual(DetailUsageRange.year.requestRange(now: now, calendar: calendar).startDate, "2025-09-28")
    }

    func testServerMessageSanitizesAndBoundsUntrustedText() {
        XCTAssertEqual(
            ServerMessage.sanitize("  bad\n\u{0000} response\ttext  ", fallback: "fallback"),
            "bad response text"
        )
        XCTAssertEqual(ServerMessage.sanitize("\n\u{0000}", fallback: "fallback"), "fallback")
        XCTAssertEqual(ServerMessage.sanitize(String(repeating: "x", count: 200), fallback: "fallback").count, 160)
    }

    func testCodexSessionLedgerUsesCumulativeHighWaterAndResumesAppend() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-ledger-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        let database = root.appendingPathComponent("usage.sqlite")
        defer { try? FileManager.default.removeItem(at: root) }

        let context = """
        {"timestamp":"2026-09-06T01:00:00Z","ordinal":1,"payload":{"type":"thread_settings_applied","thread_id":"thread-a","thread_settings":{"model":"model-a","cwd":"/tmp/project-a"}}}
        """
        let first = usageLine(ordinal: 2, responseID: "response-1", input: 100, cached: 20, output: 10, total: 110)
        let second = usageLine(ordinal: 3, responseID: "response-2", input: 160, cached: 40, output: 20, total: 180)
        try (context + "\n" + first + second).write(to: session, atomically: true, encoding: .utf8)

        let parsed = try CodexSessionReader().scan(url: session, fromOffset: 0)
        XCTAssertEqual(parsed.events.count, 3)

        let store = try LocalUsageStore(databaseURL: database)
        let initial = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        XCTAssertEqual(initial.newEvents, 2)
        XCTAssertEqual(try store.report(for: .all).totalTokens, 180)
        XCTAssertTrue(try store.report(for: .all).taskRows.isEmpty)
        XCTAssertEqual(try store.report(for: .all).modelRows.first?.tokens, 180)

        let repeatScan = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        XCTAssertEqual(repeatScan.newEvents, 0)
        XCTAssertEqual(try store.report(for: .all).totalTokens, 180)

        let partial = "{\"timestamp\":\"2026-09-06T01:03:00Z\""
        try append(partial, to: session)
        XCTAssertEqual(try store.scanSessions(rootURL: root.appendingPathComponent("sessions")).newEvents, 0)

        let suffix = ",\"ordinal\":4,\"payload\":{\"item\":{\"thread_id\":\"thread-a\",\"turn_id\":\"turn-4\",\"response_id\":\"response-3\",\"thread_token_usage\":{\"input_tokens\":180,\"cached_input_tokens\":50,\"cache_write_input_tokens\":0,\"output_tokens\":20,\"reasoning_output_tokens\":3,\"total_tokens\":200}}}}\n"
        try append(suffix, to: session)
        XCTAssertEqual(try store.scanSessions(rootURL: root.appendingPathComponent("sessions")).newEvents, 1)
        XCTAssertEqual(try store.report(for: .all).totalTokens, 200)
    }

    func testArchivedSessionsAreRebuiltBeforeActiveSessionsWithoutDoubleCounting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-archive-rebuild-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let archived = root.appendingPathComponent("archived_sessions", isDirectory: true)
        let active = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)

        let archivedEvents = """
        {"timestamp":"2026-08-01T01:00:00Z","ordinal":99,"payload":{"type":"thread_settings_applied","thread_id":"thread-a","thread_settings":{"model":"model-old","cwd":"/tmp/project-old"}}}
        {"timestamp":"2026-08-01T01:01:00Z","ordinal":100,"payload":{"item":{"thread_id":"thread-a","turn_id":"turn-1","response_id":"response-1","thread_token_usage":{"input_tokens":90,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":10,"reasoning_output_tokens":0,"total_tokens":100}}}}
        """
        let activeEvents = """
        {"timestamp":"2026-09-06T01:00:00Z","ordinal":1,"payload":{"type":"thread_settings_applied","thread_id":"thread-a","thread_settings":{"model":"model-new","cwd":"/tmp/project-new"}}}
        {"timestamp":"2026-09-06T01:01:00Z","ordinal":2,"payload":{"item":{"thread_id":"thread-a","turn_id":"turn-2","response_id":"response-2","thread_token_usage":{"input_tokens":130,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":20,"reasoning_output_tokens":0,"total_tokens":150}}}}
        """
        try archivedEvents.write(to: archived.appendingPathComponent("rollout-2026-08-01T01-00-00-thread-a.jsonl"), atomically: true, encoding: .utf8)
        try activeEvents.write(to: active.appendingPathComponent("rollout-2026-09-06T01-00-00-thread-a.jsonl"), atomically: true, encoding: .utf8)

        let store = try LocalUsageStore(
            databaseURL: root.appendingPathComponent("usage.sqlite"),
            titleIndexURL: root.appendingPathComponent("missing-index.jsonl")
        )
        let summary = try store.scanSessions(rootURLs: [active, archived])
        let report = try store.report(for: .all)

        XCTAssertEqual(summary.filesScanned, 2)
        XCTAssertEqual(summary.newEvents, 2)
        XCTAssertEqual(report.totalTokens, 150)
        XCTAssertTrue(report.taskRows.isEmpty)
    }

    func testLegacyTokenCountSnapshotsUseSessionTotalAsHighWater() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-legacy-token-count-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let archived = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        let session = archived.appendingPathComponent("rollout-2026-08-06T20-27-46-019fd70b-3f47-7e33-8384-a61dd81e232b.jsonl")
        let metadata = "{\"timestamp\":\"2026-08-06T20:27:46Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"thread-a\",\"cwd\":\"/tmp/project-a\"}}\n"
        let context = "{\"timestamp\":\"2026-08-06T20:28:00Z\",\"type\":\"turn_context\",\"payload\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}\n"
        try (metadata + context + legacyTokenCountLine(total: 110) + legacyTokenCountLine(total: 180)).write(to: session, atomically: true, encoding: .utf8)

        let readerResult = try CodexSessionReader().scan(url: session, fromOffset: 0)
        XCTAssertEqual(readerResult.events.count, 3)

        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        XCTAssertEqual(try store.scanSessions(rootURL: archived).newEvents, 2)
        XCTAssertEqual(try store.report(for: .all).totalTokens, 180)
        XCTAssertTrue(try store.report(for: .all).taskRows.isEmpty)
        XCTAssertEqual(try store.scanSessions(rootURL: archived).newEvents, 0)

        try append(legacyTokenCountLine(total: 200), to: session)
        XCTAssertEqual(try store.scanSessions(rootURL: archived).newEvents, 1)
        XCTAssertEqual(try store.report(for: .all).totalTokens, 200)
    }

    func testLedgerRebuildPreservesExistingEventPricing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-pricing-rebuild-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        let context = "{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n"
        try (context + usageLine(ordinal: 2, responseID: "response-1", input: 1_000, cached: 0, output: 100, total: 1_100)).write(to: session, atomically: true, encoding: .utf8)

        let database = root.appendingPathComponent("usage.sqlite")
        let store = try LocalUsageStore(databaseURL: database)
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let rule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.00001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.00002")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: Date(), version: "frozen-price")
        XCTAssertEqual(try store.priceUnpricedLedger(with: [rule]), 1)
        let before = try store.report(for: .all).estimatedCost

        try updateScanSchema(to: "2", databaseURL: database)
        let rebuiltStore = try LocalUsageStore(databaseURL: database)
        _ = try rebuiltStore.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        XCTAssertEqual(try rebuiltStore.report(for: .all).estimatedCost, before)
    }

    func testPricingDoesNotOverwriteAlreadyPricedLedger() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-pricing-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        defer { try? FileManager.default.removeItem(at: root) }
        try ("{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n" + usageLine(ordinal: 2, responseID: "response-1", input: 1000, cached: 0, output: 1000, total: 2000)).write(to: session, atomically: true, encoding: .utf8)
        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let rule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.00001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.00002")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: Date(), version: "test-v1")
        XCTAssertEqual(try store.priceUnpricedLedger(with: [rule]), 1)
        let first = try store.report(for: .all).estimatedCost
        let changedRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.0001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.0002")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: Date(), version: "test-v2")
        XCTAssertEqual(try store.priceUnpricedLedger(with: [changedRule]), 0)
        XCTAssertEqual(try store.report(for: .all).estimatedCost, first)
    }

    func testCurrentPricingDoesNotPriceUnselectedHistoricalEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-pricing-scope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        let context = "{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n"
        let later = usageLine(ordinal: 2, responseID: "response-2", input: 200, cached: 0, output: 20, total: 220)
            .replacingOccurrences(of: "2026-09-06T01:02:00Z", with: "2026-09-07T01:02:00Z")
        try (context + usageLine(ordinal: 1, responseID: "response-1", input: 100, cached: 0, output: 10, total: 110) + later).write(to: session, atomically: true, encoding: .utf8)

        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let capturedAt = ISO8601DateFormatter().date(from: "2026-09-08T01:00:00Z")!
        let rule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.00001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.00002")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: capturedAt, version: "current-rate")
        let transition = try store.savePricingRules([rule])
        let start = ISO8601DateFormatter().date(from: "2026-09-06T00:00:00Z")!
        let end = ISO8601DateFormatter().date(from: "2026-09-07T00:00:00Z")!

        XCTAssertEqual(try store.priceUnpricedLedger(with: [rule], transition: transition, restrictedTo: DateInterval(start: start, end: end)), 1)
        XCTAssertEqual(try store.report(for: .all).unpricedTokens, 110)
    }

    func testRevisitedPricingVersionIsStoredOnceAndCanBeComparedSafely() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-pricing-repeat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("usage.sqlite")
        let store = try LocalUsageStore(databaseURL: database)

        func rule(version: String, multiplier: String, capturedAt: String) -> ModelPricingRule {
            ModelPricingRule(
                id: nil,
                model: "model-a",
                inputPricePerToken: Decimal(string: "0.00001")!,
                cacheReadPricePerToken: Decimal(string: "0.000001")!,
                cacheWritePricePerToken: Decimal(string: "0.00001")!,
                outputPricePerToken: Decimal(string: "0.00002")!,
                accountMultiplier: Decimal(string: multiplier)!,
                capturedAt: ISO8601DateFormatter().date(from: capturedAt)!,
                version: version
            )
        }

        let initial = rule(version: "snapshot-a", multiplier: "0.16", capturedAt: "2026-09-15T08:00:00Z")
        let temporary = rule(version: "snapshot-b", multiplier: "0.18", capturedAt: "2026-09-15T08:01:00Z")
        let restored = rule(version: "snapshot-a", multiplier: "0.16", capturedAt: "2026-09-15T08:02:00Z")
        let followUp = rule(version: "snapshot-a", multiplier: "0.16", capturedAt: "2026-09-15T08:03:00Z")

        _ = try store.savePricingRules([initial])
        _ = try store.savePricingRules([temporary])
        _ = try store.savePricingRules([restored])
        let transition = try store.savePricingRules([followUp])

        XCTAssertFalse(transition.isRateChange)
        XCTAssertEqual(try pricingRuleCount(version: "snapshot-a", databaseURL: database), 1)
    }

    func testPricingChangeKeepsTheObservationGapPending() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-pricing-timeline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        let context = "{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n"
        try (context + usageLine(ordinal: 1, responseID: "response-1", input: 100, cached: 0, output: 10, total: 110)).write(to: session, atomically: true, encoding: .utf8)

        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let firstCapturedAt = ISO8601DateFormatter().date(from: "2026-09-06T01:10:00Z")!
        let firstRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.00001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.00002")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: firstCapturedAt, version: "rate-016")
        let firstTransition = try store.savePricingRules([firstRule])
        XCTAssertFalse(firstTransition.isRateChange)
        XCTAssertEqual(try store.priceUnpricedLedger(with: [firstRule], transition: firstTransition), 1)

        let boundaryLine = usageLine(ordinal: 2, responseID: "response-2", input: 200, cached: 0, output: 20, total: 220)
            .replacingOccurrences(of: "2026-09-06T01:02:00Z", with: "2026-09-06T01:15:00Z")
        try append(boundaryLine, to: session)
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let secondCapturedAt = ISO8601DateFormatter().date(from: "2026-09-06T01:20:00Z")!
        let secondRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.00001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.00002")!, accountMultiplier: Decimal(string: "0.18")!, capturedAt: secondCapturedAt, version: "rate-018")
        let secondTransition = try store.savePricingRules([secondRule])
        XCTAssertTrue(secondTransition.isRateChange)
        XCTAssertEqual(try store.priceUnpricedLedger(with: [secondRule], transition: secondTransition), 1)

        let report = try store.report(for: .all)
        XCTAssertEqual(report.pricingEvidence.legacyCurrentRateTokens, 110)
        XCTAssertEqual(report.pricingEvidence.boundaryPendingTokens, 110)
        XCTAssertEqual(report.unpricedTokens, 110)
        XCTAssertEqual(report.estimatedCost, firstRule.estimate(for: TokenBreakdown(input: 100, cachedInput: 0, cacheWriteInput: 0, output: 10, reasoningOutput: 3, total: 110)))
        XCTAssertTrue(report.pricingEvidence.hasHistoricalUncertainty)
    }

    func testSnapshotOnlyDirectoryChangeRepairsEquivalentPendingEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-snapshot-only-repair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        let context = "{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n"
        let pendingLine = usageLine(ordinal: 2, responseID: "response-1", input: 100, cached: 20, output: 10, total: 110)
            .replacingOccurrences(of: "2026-09-06T01:02:00Z", with: "2026-09-06T01:15:00Z")
        try (context + pendingLine).write(to: session, atomically: true, encoding: .utf8)

        let database = root.appendingPathComponent("usage.sqlite")
        let store = try LocalUsageStore(databaseURL: database)
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let firstCapturedAt = ISO8601DateFormatter().date(from: "2026-09-06T01:10:00Z")!
        let secondCapturedAt = ISO8601DateFormatter().date(from: "2026-09-06T01:20:00Z")!
        let activeRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.00001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.00002")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: firstCapturedAt, version: "directory-v1")
        let firstObservation = try store.savePricingObservation(PricingRateObservation(multipliers: [Decimal(string: "0.16")!], capturedAt: firstCapturedAt, source: "test"))
        let firstTransition = try store.savePricingRules([activeRule], rateTransition: firstObservation)
        XCTAssertEqual(try store.priceUnpricedLedger(with: [activeRule], transition: firstTransition), 1)

        // Simulate a prior build that conservatively marked this event pending
        // when the channel directory later gained an unrelated model.
        try markLedgerAsBoundaryPending(databaseURL: database)
        let addedRule = ModelPricingRule(id: nil, model: "model-b", inputPricePerToken: Decimal(string: "0.00002")!, cacheReadPricePerToken: Decimal(string: "0.000002")!, cacheWritePricePerToken: Decimal(string: "0.00002")!, outputPricePerToken: Decimal(string: "0.00004")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: secondCapturedAt, version: "directory-v2")
        let currentRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: activeRule.inputPricePerToken, cacheReadPricePerToken: activeRule.cacheReadPricePerToken, cacheWritePricePerToken: activeRule.cacheWritePricePerToken, outputPricePerToken: activeRule.outputPricePerToken, accountMultiplier: activeRule.accountMultiplier, capturedAt: secondCapturedAt, version: "directory-v2")
        let secondObservation = try store.savePricingObservation(PricingRateObservation(multipliers: [Decimal(string: "0.16")!], capturedAt: secondCapturedAt, source: "test"))
        _ = try store.savePricingRules([currentRule, addedRule], rateTransition: secondObservation)

        XCTAssertEqual(try store.repairSnapshotOnlyBoundaries(), 1)
        let report = try store.report(for: .all)
        XCTAssertEqual(report.unpricedTokens, 0)
        XCTAssertEqual(report.pricingEvidence.boundaryPendingTokens, 0)
        XCTAssertEqual(report.estimatedCost, activeRule.estimate(for: TokenBreakdown(input: 100, cachedInput: 20, cacheWriteInput: 0, output: 10, reasoningOutput: 3, total: 110)))
    }

    func testPreReleasePerMillionPricingIsCorrectedOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-pricing-migration-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        defer { try? FileManager.default.removeItem(at: root) }
        let context = "{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/SI Agents/IceMagicPanel\"}}}\n"
        try (context + usageLine(ordinal: 2, responseID: "response-1", input: 1_000, cached: 0, output: 100, total: 1_100)).write(to: session, atomically: true, encoding: .utf8)

        let database = root.appendingPathComponent("usage.sqlite")
        let store = try LocalUsageStore(databaseURL: database)
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let legacyRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.00001")!, cacheReadPricePerToken: Decimal(string: "0.000001")!, cacheWritePricePerToken: Decimal(string: "0.00001")!, outputPricePerToken: Decimal(string: "0.00002")!, accountMultiplier: Decimal(string: "0.16")!, capturedAt: Date(), version: "pricing-v1-bad")
        XCTAssertEqual(try store.priceUnpricedLedger(with: [legacyRule]), 1)
        let correctEstimate = try store.report(for: .all).estimatedCost
        try overwriteLedgerEstimate(databaseURL: database, cost: "0", version: "pricing-v1-bad")

        let correctedRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: legacyRule.inputPricePerToken, cacheReadPricePerToken: legacyRule.cacheReadPricePerToken, cacheWritePricePerToken: legacyRule.cacheWritePricePerToken, outputPricePerToken: legacyRule.outputPricePerToken, accountMultiplier: legacyRule.accountMultiplier, capturedAt: Date(), version: "pricing-v2-fixed")
        XCTAssertEqual(try store.correctPreReleasePerMillionPricing(with: [correctedRule]), 1)
        XCTAssertEqual(try store.report(for: .all).estimatedCost, correctEstimate)
        XCTAssertEqual(try store.correctPreReleasePerMillionPricing(with: [correctedRule]), 0)
    }

    func testTaskRankingPrefersKnownModelOverEarlyUnknownSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-task-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        let first = usageLine(ordinal: 1, responseID: "response-1", input: 100, cached: 0, output: 10, total: 110)
        let context = "{\"timestamp\":\"2026-09-06T01:02:00Z\",\"ordinal\":2,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n"
        let second = usageLine(ordinal: 3, responseID: "response-2", input: 200, cached: 0, output: 20, total: 220)
        try (first + context + second).write(to: session, atomically: true, encoding: .utf8)

        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        XCTAssertTrue(try store.report(for: .all).taskRows.isEmpty)
    }

    func testLocalTaskTitleIndexUsesMostRecentRenameWithoutPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-title-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        let context = "{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n"
        try (context + usageLine(ordinal: 2, responseID: "response-1", input: 100, cached: 0, output: 10, total: 110)).write(to: session, atomically: true, encoding: .utf8)
        let indexURL = root.appendingPathComponent("session_index.jsonl")
        try Data("{\"id\":\"thread-a\",\"thread_name\":\"旧名称\",\"updated_at\":\"2026-09-06T01:00:00Z\"}\n{\"id\":\"thread-a\",\"thread_name\":\"Mac | IceMagicPanel\",\"updated_at\":\"2026-09-06T02:00:00Z\"}\n".utf8).write(to: indexURL)

        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"), titleIndexURL: indexURL)
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let report = try store.report(for: .all)
        XCTAssertEqual(report.taskRows.first?.title, "Mac | IceMagicPanel")
        XCTAssertEqual(report.taskRows.first?.detail, "项目：project-a · model-a")
        XCTAssertEqual(report.projectRows.first?.title, "project-a")
        XCTAssertEqual(report.projectRows.first?.detail, "项目目录")
        XCTAssertNotEqual(report.taskRows.first?.title, report.projectRows.first?.title)
    }

    func testPricingSnapshotUsesFourRatesAndFreezesSourceMultiplier() throws {
        let payload = Data("""
        {"code":0,"data":[{"supported_models":[{"name":"model-a","rate_multiplier":"3","pricing":{"input_price":"0.00001","cache_read_price":"0.000001","cache_write_price":"0.0000025","output_price":"0.00002"}}]}]}
        """.utf8)
        let snapshot = try PricingService().makeSnapshot(from: payload, accountMultiplier: Decimal(string: "0.16")!, capturedAt: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(snapshot.rules.count, 1)
        XCTAssertEqual(snapshot.rules[0].sourceMultiplier, Decimal(string: "3"))
        XCTAssertEqual(snapshot.rules[0].accountMultiplier, Decimal(string: "0.16"))
        XCTAssertTrue(snapshot.version.hasPrefix("pricing-v2-"))

        let estimated = snapshot.rules[0].estimate(for: TokenBreakdown(
            input: 1_000_000,
            cachedInput: 100_000,
            cacheWriteInput: 100_000,
            output: 1_000_000,
            reasoningOutput: 500_000,
            total: 2_000_000
        ))
        XCTAssertEqual(estimated, Decimal(string: "4.536"))
    }

    func testSol61NewCatalogPriceUsesPerTokenRatesAndObservedMultiplier() throws {
        // Website displays these per-token API fields multiplied by 1M.
        // Fixture only: production must fetch the catalog, never alias sol6.
        let payload = Data("""
        {"data":{"channels":[{"supported_models":[{"name":"gpt-6.1-sol","pricing":{"billing_mode":"token","input_price":"0.000002","cache_read_price":"0.0000001","cache_write_price":"0.0000025","output_price":"0.00001"}}]}]}}
        """.utf8)
        let usage = TokenBreakdown(input: 1_000_000, cachedInput: 100_000,
                                   cacheWriteInput: 100_000, output: 1_000_000,
                                   reasoningOutput: 500_000, total: 2_000_000)
        for (rate, expected) in [("0.16", "1.8976"), ("0.28", "3.3208")] {
            let snapshot = try PricingService().makeSnapshot(
                from: payload, accountMultiplier: Decimal(string: rate)!,
                capturedAt: Date(timeIntervalSince1970: 1_000))
            let rule = try XCTUnwrap(snapshot.rules.first)
            XCTAssertEqual(snapshot.rules.count, 1)
            XCTAssertEqual(rule.model, "gpt-6.1-sol")
            XCTAssertEqual(rule.estimate(for: usage), Decimal(string: expected))
        }
        let missing = Data("""
        {"data":[{"supported_models":[{"name":"gpt-6.1-sol"}]}]}
        """.utf8)
        XCTAssertThrowsError(try PricingService().makeSnapshot(
            from: missing, accountMultiplier: Decimal(string: "0.16")!))
    }

    func testHistoricalCurrentPriceReferenceDoesNotWriteLedgerOrReconcile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-reference-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let index = root.appendingPathComponent("index.jsonl")
        try "{\"id\":\"thread-a\",\"thread_name\":\"Reference test\"}\n".write(to: index, atomically: true, encoding: .utf8)
        let session = root.appendingPathComponent("rollout-test.jsonl")
        let context = "{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n"
        try (context + usageLine(ordinal: 2, responseID: "r1", input: 1000, cached: 0, output: 100, total: 1100)).write(to: session, atomically: true, encoding: .utf8)
        let database = root.appendingPathComponent("usage.sqlite")
        let store = try LocalUsageStore(databaseURL: database, titleIndexURL: index)
        _ = try store.scanSessions(rootURL: root)
        XCTAssertNil(try store.report(for: .all).taskRows.first?.currentPriceReference)
        let now = Date()
        func saveReference(rate: String, at date: Date) throws {
            _ = try store.savePricingObservation(PricingRateObservation(multipliers: [Decimal(string: rate)!], capturedAt: date, source: "test"))
            _ = try store.savePricingRules([ModelPricingRule(id: nil, model: "model-a", inputPricePerToken: Decimal(string: "0.000002")!, cacheReadPricePerToken: 0, cacheWritePricePerToken: 0, outputPricePerToken: Decimal(string: "0.00001")!, accountMultiplier: Decimal(string: rate)!, capturedAt: date, version: "test-reference-\(rate)")])
        }
        try saveReference(rate: "0.16", at: now)
        let first = try store.report(for: .all)
        let firstRow = try XCTUnwrap(first.taskRows.first)
        XCTAssertEqual(firstRow.currentPriceReference?.amount, Decimal(string: "0.00048"))
        XCTAssertEqual(firstRow.currentPriceReference?.isPartial, false)
        XCTAssertTrue(firstRow.amountLabel.hasPrefix("参考≈"))
        XCTAssertNil(first.estimatedCost)
        XCTAssertEqual(first.unpricedTokens, 1100)
        let calibration = BillingCalibration(actualCost: 5, actualTokens: 1100, updatedAt: now, keyName: "test")
        XCTAssertEqual(BillingReconciler().reconcile(report: first, calibration: calibration).unallocatedCost, 5)

        try markLedgerAsBoundaryPending(databaseURL: database)
        try saveReference(rate: "0.28", at: now.addingTimeInterval(1))
        let changed = try store.report(for: .all)
        XCTAssertEqual(changed.taskRows.first?.currentPriceReference?.amount, Decimal(string: "0.00084"))
        XCTAssertNil(changed.estimatedCost)
        XCTAssertEqual(changed.pricingEvidence.boundaryPendingTokens, 1100)

        // The same task gains an unknown-model segment. Never call its
        // partially covered what-if amount a full-task reference.
        let unknownContext = context.replacingOccurrences(of: "model-a", with: "unknown-model")
        try append(unknownContext + usageLine(ordinal: 4, responseID: "r2", input: 2000, cached: 0, output: 200, total: 2200), to: session)
        _ = try store.scanSessions(rootURL: root)
        let partial = try store.report(for: .all)
        let partialRow = try XCTUnwrap(partial.taskRows.first)
        XCTAssertEqual(partialRow.currentPriceReference?.coveredTokens, 1100)
        XCTAssertEqual(partialRow.currentPriceReference?.totalTokens, 2200)
        XCTAssertTrue(partialRow.amountLabel.hasPrefix("部分参考≈"))
        XCTAssertNil(partial.modelRows.first(where: { $0.title == "unknown-model" })?.currentPriceReference)
        XCTAssertNil(partial.estimatedCost)
        XCTAssertEqual(partial.unpricedTokens, 2200)
        _ = try store.savePricingObservation(PricingRateObservation(multipliers: [], capturedAt: now.addingTimeInterval(2), source: "test-ambiguous"))
        XCTAssertNil(try store.report(for: .all).taskRows.first?.currentPriceReference)
    }

    func testReferenceDoesNotReplaceSavedRankAmount() {
        let row = BillingRankRow(id: "a", title: "a", detail: "a", tokens: 100, estimatedCost: 2, unpricedTokens: 0)
        XCTAssertEqual(row.amountLabel, TaskUsageFormat.currency(2))
        XCTAssertNil(row.currentPriceReference)
        let partial = BillingRankRow(id: "a", title: "a", detail: "a", tokens: 100, estimatedCost: 2, unpricedTokens: 50)
        XCTAssertTrue(partial.amountLabel.contains("部分"))
    }

    func testSavedLocalReferenceSnapshotWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["ICEMAGIC_REFERENCE_LEDGER_COPY"] else {
            throw XCTSkip("Read-only-source ledger copy verification is opt-in")
        }
        let store = try LocalUsageStore(databaseURL: URL(fileURLWithPath: path))
        let report = try store.report(for: .all)
        XCTAssertTrue(report.modelRows.contains { $0.title == "gpt-6.1-sol" && $0.currentPriceReference != nil })
        XCTAssertTrue(report.taskRows.contains { $0.currentPriceReference != nil })
    }

    func testCalibrationPersistsByPeriodAndKeepsDifferenceUnallocated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-calibration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12))!
        let evidence = BillingRateEvidence(multiplier: Decimal(string: "0.16")!, verification: .currentVerified, observedAt: now)
        let calibration = BillingCalibration(actualCost: Decimal(string: "7.50")!, actualTokens: 3_000_000, updatedAt: now, keyName: "Mac Mini Codex", rateEvidence: evidence)
        try store.saveCalibration(calibration, for: .today, now: now, calendar: calendar)
        XCTAssertEqual(try store.calibration(for: .today, now: now, calendar: calendar), calibration)
        XCTAssertNil(try store.calibration(for: .yesterday, now: now, calendar: calendar))

        let report = TaskUsageReport(totalTokens: 2_500_000, estimatedCost: Decimal(string: "6.25"), unpricedTokens: 0, taskRows: [], projectRows: [], modelRows: [], latestEventAt: now, localUpdatedAt: now)
        let result = BillingReconciler().reconcile(report: report, calibration: calibration)
        XCTAssertEqual(result.unallocatedCost, Decimal(string: "1.25"))
        XCTAssertEqual(result.serverActualTokens, 3_000_000)
        XCTAssertEqual(result.serverOnlyTokens, 500_000)
    }

    func testRemoteBillingParsersUseNamedKeyAndEnvelopeTotals() {
        let keys = Data("""
        {"code":0,"data":{"items":[{"id":42,"name":"Other"},{"id":"mac-key","name":"Mac Mini Codex"}]}}
        """.utf8)
        XCTAssertEqual(APIKeyResolver.keyID(named: "Mac Mini Codex", in: keys), "mac-key")

        let stats = Data("""
        {"code":0,"data":{"actual_cost":"12.3456","total_tokens":"987654"}}
        """.utf8)
        XCTAssertEqual(
            UsageStatsResolver.totals(in: stats),
            UsageStatsResolver.Totals(actualCost: Decimal(string: "12.3456")!, totalTokens: 987_654)
        )
    }

    func testGroupRateObservationRequiresOneUniqueServerRate() {
        let oneRate = Data("{\"data\":{\"groups\":[{\"group_name\":\"特价-0.18X\"}]}}".utf8)
        let one = GroupRateResolver.observation(in: oneRate, capturedAt: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(one.multipliers, [Decimal(string: "0.18")!])
        XCTAssertEqual(one.confirmedMultiplier, Decimal(string: "0.18")!)

        let mixedRates = Data("{\"data\":{\"groups\":[{\"group_name\":\"成本-0.15X\"},{\"group_name\":\"特价-0.18X\"}]}}".utf8)
        let mixed = GroupRateResolver.observation(in: mixedRates, capturedAt: Date(timeIntervalSince1970: 1_000))
        XCTAssertNil(mixed.confirmedMultiplier)
        XCTAssertTrue(mixed.isAmbiguous)
    }

    func testServerModelUsageResolverUsesOnlyModelStatsAndMergesModelRows() {
        let payload = Data("""
        {"code":0,"data":{"actual_cost":"99.0","model_stats":[
          {"model_name":"gpt-6-astra","actual_cost":"1.20","total_tokens":"1200000"},
          {"model_name":"GPT-6-ASTRA","actual_cost":"0.30","total_tokens":300000},
          {"model":"gpt-5.6-terra","actual_cost":0.40,"total_tokens":400000}
        ]}}
        """.utf8)
        XCTAssertEqual(
            ServerModelUsageResolver.usages(in: payload),
            [
                ServerModelUsage(model: "gpt-5.6-terra", actualCost: Decimal(string: "0.40")!, totalTokens: 400_000),
                ServerModelUsage(model: "gpt-6-astra", actualCost: Decimal(string: "1.50")!, totalTokens: 1_500_000)
            ]
        )
    }

    func testRateSnapshotPathUsesOneKeyAndToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 14))!
        let path = RemoteBillingService.rateSnapshotPath(keyID: "mac-key", now: now, calendar: calendar)
        let components = URLComponents(string: "https://api.icemagic.cn\(path)")
        XCTAssertEqual(components?.path, "/usage/dashboard/snapshot-v2")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "api_key_id" })?.value, "mac-key")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "start_date" })?.value, "2026-09-06")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "end_date" })?.value, "2026-09-06")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "include_group_stats" })?.value, "true")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "include_model_stats" })?.value, "true")
    }

    func testHistoricalRateSnapshotUsesSelectedDatesAndPreservesEvidenceStatus() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 17))!
        let path = RemoteBillingService.rateSnapshotPath(selection: .preset(.yesterday), keyID: "mac-key", now: now, calendar: calendar)
        let query = URLComponents(string: "https://api.icemagic.cn\(path ?? "")")?.queryItems
        XCTAssertEqual(query?.first(where: { $0.name == "start_date" })?.value, "2026-09-14")
        XCTAssertEqual(query?.first(where: { $0.name == "end_date" })?.value, "2026-09-14")

        let observation = PricingRateObservation(multipliers: [Decimal(string: "0.08")!], capturedAt: now, source: "test")
        let yesterday = RemoteBillingService.rateEvidence(for: .preset(.yesterday), observation: observation, now: now, calendar: calendar)
        XCTAssertEqual(yesterday.multiplier, Decimal(string: "0.08"))
        XCTAssertEqual(yesterday.verification, .historicalVerified)

        let current = RemoteBillingService.rateEvidence(for: .preset(.today), observation: observation, now: now, calendar: calendar)
        XCTAssertEqual(current.verification, .currentVerified)

        let ambiguous = RemoteBillingService.rateEvidence(for: .preset(.yesterday), observation: PricingRateObservation(multipliers: [Decimal(string: "0.08")!, Decimal(string: "0.16")!], capturedAt: now, source: "test"), now: now, calendar: calendar)
        XCTAssertEqual(ambiguous.verification, .historicalUnverified)
    }

    func testCumulativeBillingKeepsTheMacKeyFilterAndUsesExplicitHistoricalDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 14))!

        let path = RemoteBillingService.usageStatsPath(
            range: .all,
            keyID: "mac-key",
            now: now,
            calendar: calendar
        )
        let components = URLComponents(string: "https://api.icemagic.cn\(path)")
        let query = components?.queryItems

        XCTAssertEqual(components?.path, "/usage/stats")
        XCTAssertEqual(query?.first(where: { $0.name == "api_key_id" })?.value, "mac-key")
        XCTAssertEqual(query?.first(where: { $0.name == "start_date" })?.value, "2000-01-01")
        XCTAssertEqual(query?.first(where: { $0.name == "end_date" })?.value, "2026-09-06")
        XCTAssertNil(query?.first(where: { $0.name == "period" }))

        let snapshotPath = RemoteBillingService.rateSnapshotPath(
            selection: .preset(.all),
            keyID: "mac-key",
            now: now,
            calendar: calendar
        )
        let snapshotQuery = URLComponents(string: "https://api.icemagic.cn\(snapshotPath ?? "")")?.queryItems
        XCTAssertEqual(snapshotQuery?.first(where: { $0.name == "start_date" })?.value, "2000-01-01")
        XCTAssertEqual(snapshotQuery?.first(where: { $0.name == "end_date" })?.value, "2026-09-06")
        XCTAssertEqual(snapshotQuery?.first(where: { $0.name == "include_model_stats" })?.value, "true")
    }

    func testUsageStatsDatesUseInclusiveServerEndDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 17))!

        for (range, start, end) in [
            (TaskUsageRange.today, "2026-09-06", "2026-09-06"),
            (.yesterday, "2026-09-05", "2026-09-05"),
            (.days7, "2026-08-31", "2026-09-06"),
            (.days30, "2026-08-08", "2026-09-06")
        ] {
            let path = RemoteBillingService.usageStatsPath(range: range, keyID: "mac-key", now: now, calendar: calendar)
            let items = URLComponents(string: "https://api.icemagic.cn\(path)")?.queryItems
            XCTAssertEqual(items?.first(where: { $0.name == "start_date" })?.value, start)
            XCTAssertEqual(items?.first(where: { $0.name == "end_date" })?.value, end)
        }
    }

    func testCustomTaskUsageSelectionCoversWholeSelectedDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let day = calendar.date(from: DateComponents(year: 2026, month: 9, day: 4, hour: 16))!
        let selection = TaskUsageSelection.custom(startDate: day, endDate: day)
        let interval = selection.interval(calendar: calendar)

        XCTAssertEqual(interval?.start, calendar.date(from: DateComponents(year: 2026, month: 9, day: 4)))
        XCTAssertEqual(interval?.end, calendar.date(from: DateComponents(year: 2026, month: 9, day: 5)))
    }

    func testCustomTaskUsageRangeUsesExactInclusiveServerDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 4))!
        let end = calendar.date(from: DateComponents(year: 2026, month: 9, day: 5))!
        let path = RemoteBillingService.usageStatsPath(
            selection: .custom(startDate: start, endDate: end),
            keyID: "mac-key",
            now: end,
            calendar: calendar
        )
        let query = URLComponents(string: "https://api.icemagic.cn\(path)")?.queryItems

        XCTAssertEqual(query?.first(where: { $0.name == "api_key_id" })?.value, "mac-key")
        XCTAssertEqual(query?.first(where: { $0.name == "start_date" })?.value, "2026-09-04")
        XCTAssertEqual(query?.first(where: { $0.name == "end_date" })?.value, "2026-09-05")
    }

    func testSessionReaderSkipsLargeIrrelevantLinesWithoutLosingUsageEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-streaming-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = root.appendingPathComponent("rollout-test.jsonl")
        let irrelevant = "{\"type\":\"response\",\"body\":\"" + String(repeating: "x", count: 1_100_000) + "\"}\n"
        try (irrelevant + usageLine(ordinal: 1, responseID: "response-1", input: 10, cached: 0, output: 2, total: 12)).write(to: session, atomically: true, encoding: .utf8)

        let result = try CodexSessionReader().scan(url: session, fromOffset: 0)
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.nextOffset, UInt64((try Data(contentsOf: session)).count))
    }

    func testSessionReaderParsesFractionalTimestampWithoutEpochFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-fractional-time-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = root.appendingPathComponent("rollout-test.jsonl")
        let line = usageLine(ordinal: 1, responseID: "response-1", input: 10, cached: 0, output: 2, total: 12)
            .replacingOccurrences(of: "2026-09-06T01:01:00Z", with: "2026-09-06T01:01:00.123Z")
        try line.write(to: session, atomically: true, encoding: .utf8)

        let result = try CodexSessionReader().scan(url: session, fromOffset: 0)
        guard case .snapshot(let snapshot)? = result.events.first else {
            return XCTFail("Expected a usage snapshot")
        }
        XCTAssertEqual(snapshot.timestamp.timeIntervalSince1970, 1_788_656_460.123, accuracy: 0.001)
        XCTAssertGreaterThan(snapshot.timestamp.timeIntervalSince1970, 1_700_000_000)
    }

    func testSessionReaderAcceptsCompleteFinalRecordWithoutNewline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-final-record-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = root.appendingPathComponent("rollout-test.jsonl")
        let record = usageLine(ordinal: 1, responseID: "response-1", input: 10, cached: 0, output: 2, total: 12)
            .trimmingCharacters(in: .newlines)
        try record.write(to: session, atomically: true, encoding: .utf8)

        let result = try CodexSessionReader().scan(url: session, fromOffset: 0)
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.nextOffset, UInt64((try Data(contentsOf: session)).count))
        XCTAssertFalse(result.wasTruncated)
    }

    func testCurrencyDisplayRoundsToTwoYuanDecimals() {
        XCTAssertEqual(TaskUsageFormat.currency(Decimal(string: "12.3456")), "¥12.35")
        XCTAssertEqual(TaskUsageFormat.currency(nil), "待定价")
    }

    func testLegacyEpochLedgerRowsAreRepairedFromTheirSourceEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-epoch-repair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        let database = root.appendingPathComponent("usage.sqlite")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        try usageLine(ordinal: 1, responseID: "response-1", input: 100, cached: 0, output: 10, total: 110)
            .replacingOccurrences(of: "2026-09-06T01:01:00Z", with: "2026-09-06T01:01:00.123Z")
            .write(to: session, atomically: true, encoding: .utf8)

        let originalStore = try LocalUsageStore(databaseURL: database)
        _ = try originalStore.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        try updateLedgerTime(to: 0, databaseURL: database)

        let repairedStore = try LocalUsageStore(databaseURL: database)
        _ = try repairedStore.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12))!
        XCTAssertEqual(try repairedStore.report(for: .today, now: now, calendar: calendar).totalTokens, 110)
    }

    private func usageLine(ordinal: Int, responseID: String, input: Int, cached: Int, output: Int, total: Int) -> String {
        "{\"timestamp\":\"2026-09-06T01:0\(ordinal):00Z\",\"ordinal\":\(ordinal),\"payload\":{\"item\":{\"thread_id\":\"thread-a\",\"turn_id\":\"turn-\(ordinal)\",\"response_id\":\"\(responseID)\",\"thread_token_usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":\(cached),\"cache_write_input_tokens\":0,\"output_tokens\":\(output),\"reasoning_output_tokens\":3,\"total_tokens\":\(total)}}}}\n"
    }

    private func legacyTokenCountLine(total: Int) -> String {
        let input = total - 10
        let second = String(format: "%02d", total % 60)
        return "{\"timestamp\":\"2026-08-06T20:29:\(second)Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":10,\"cached_input_tokens\":0,\"cache_write_input_tokens\":0,\"output_tokens\":1,\"reasoning_output_tokens\":0,\"total_tokens\":11},\"total_token_usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":0,\"cache_write_input_tokens\":0,\"output_tokens\":10,\"reasoning_output_tokens\":0,\"total_tokens\":\(total)},\"model_context_window\":272000}}}\n"
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func updateLedgerTime(to timestamp: Double, databaseURL: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            return XCTFail("Unable to open test database")
        }
        defer { sqlite3_close(database) }
        let sql = "UPDATE usage_ledger SET occurred_at = \(timestamp)"
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            return XCTFail("Unable to update test ledger")
        }
    }

    private func pricingRuleCount(version: String, databaseURL: URL) throws -> Int {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            XCTFail("Unable to open test database")
            return 0
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT COUNT(*) FROM pricing_rules WHERE version = ?"
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_bind_text(statement, 1, version, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            XCTFail("Unable to count test pricing rules")
            return 0
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func updateScanSchema(to value: String, databaseURL: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            return XCTFail("Unable to open test database")
        }
        defer { sqlite3_close(database) }
        let sql = "UPDATE ledger_metadata SET value = '\(value)' WHERE key = 'scan_schema'"
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            return XCTFail("Unable to update scan schema")
        }
    }

    private func overwriteLedgerEstimate(databaseURL: URL, cost: String, version: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            return XCTFail("Unable to open test database")
        }
        defer { sqlite3_close(database) }
        let sql = "UPDATE usage_ledger SET estimated_cost = '\(cost)', pricing_version = '\(version)'"
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            return XCTFail("Unable to update test ledger")
        }
    }

    private func markLedgerAsBoundaryPending(databaseURL: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            return XCTFail("Unable to open test database")
        }
        defer { sqlite3_close(database) }
        let sql = "UPDATE usage_ledger SET estimated_cost = NULL, pricing_version = NULL, pricing_provenance = 'boundary-pending'"
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            return XCTFail("Unable to mark pending pricing")
        }
    }
}
