import XCTest
@testable import IceMagicPanel

final class IceMagicPanelTests: XCTestCase {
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
        XCTAssertEqual(try store.report(for: .all).taskRows.first?.title, "任务 thread-a")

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

    func testPricingDoesNotOverwriteAlreadyPricedLedger() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-pricing-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-test.jsonl")
        defer { try? FileManager.default.removeItem(at: root) }
        try ("{\"timestamp\":\"2026-09-06T01:00:00Z\",\"ordinal\":1,\"payload\":{\"type\":\"thread_settings_applied\",\"thread_id\":\"thread-a\",\"thread_settings\":{\"model\":\"model-a\",\"cwd\":\"/tmp/project-a\"}}}\n" + usageLine(ordinal: 2, responseID: "response-1", input: 1000, cached: 0, output: 1000, total: 2000)).write(to: session, atomically: true, encoding: .utf8)
        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        _ = try store.scanSessions(rootURL: root.appendingPathComponent("sessions"))
        let rule = ModelPricingRule(id: nil, model: "model-a", inputPricePerMillion: 10, cacheReadPricePerMillion: 1, cacheWritePricePerMillion: 10, outputPricePerMillion: 20, accountMultiplier: Decimal(string: "0.16")!, capturedAt: Date(), version: "test-v1")
        XCTAssertEqual(try store.priceUnpricedLedger(with: [rule]), 1)
        let first = try store.report(for: .all).estimatedCost
        let changedRule = ModelPricingRule(id: nil, model: "model-a", inputPricePerMillion: 100, cacheReadPricePerMillion: 1, cacheWritePricePerMillion: 10, outputPricePerMillion: 200, accountMultiplier: Decimal(string: "0.16")!, capturedAt: Date(), version: "test-v2")
        XCTAssertEqual(try store.priceUnpricedLedger(with: [changedRule]), 0)
        XCTAssertEqual(try store.report(for: .all).estimatedCost, first)
    }

    func testPricingSnapshotUsesFourRatesAndFreezesSourceMultiplier() throws {
        let payload = Data("""
        {"code":0,"data":[{"supported_models":[{"name":"model-a","rate_multiplier":"3","pricing":{"input_price":"10","cache_read_price":1,"cache_write_price":"2.5","output_price":20}}]}]}
        """.utf8)
        let snapshot = try PricingService().makeSnapshot(from: payload, capturedAt: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(snapshot.rules.count, 1)
        XCTAssertEqual(snapshot.rules[0].sourceMultiplier, Decimal(string: "3"))
        XCTAssertTrue(snapshot.version.hasPrefix("pricing-v1-"))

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

    func testCalibrationPersistsByPeriodAndKeepsDifferenceUnallocated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-calibration-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LocalUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12))!
        let calibration = BillingCalibration(actualCost: Decimal(string: "7.50")!, actualTokens: 3_000_000, updatedAt: now, keyName: "Mac Mini Codex")
        try store.saveCalibration(calibration, for: .today, now: now, calendar: calendar)
        XCTAssertEqual(try store.calibration(for: .today, now: now, calendar: calendar), calibration)
        XCTAssertNil(try store.calibration(for: .yesterday, now: now, calendar: calendar))

        let report = TaskUsageReport(totalTokens: 2_500_000, estimatedCost: Decimal(string: "6.25"), unpricedTokens: 0, taskRows: [], projectRows: [], modelRows: [], latestEventAt: now, localUpdatedAt: now)
        let result = BillingReconciler().reconcile(report: report, calibration: calibration)
        XCTAssertEqual(result.unallocatedCost, Decimal(string: "1.25"))
        XCTAssertEqual(result.serverActualTokens, 3_000_000)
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

    private func usageLine(ordinal: Int, responseID: String, input: Int, cached: Int, output: Int, total: Int) -> String {
        "{\"timestamp\":\"2026-09-06T01:0\(ordinal):00Z\",\"ordinal\":\(ordinal),\"payload\":{\"item\":{\"thread_id\":\"thread-a\",\"turn_id\":\"turn-\(ordinal)\",\"response_id\":\"\(responseID)\",\"thread_token_usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":\(cached),\"cache_write_input_tokens\":0,\"output_tokens\":\(output),\"reasoning_output_tokens\":3,\"total_tokens\":\(total)}}}}\n"
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}
