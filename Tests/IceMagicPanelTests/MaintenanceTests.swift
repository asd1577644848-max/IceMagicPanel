import XCTest
import AppKit
@testable import IceMagicPanel

@MainActor
final class MaintenanceTests: XCTestCase {
    private let credentials = StoredCredentials(accessToken: "fixture-access", refreshToken: "fixture-refresh")

    func testConcurrentRenewalAndLate401ShareOneCommit() async throws {
        let coordinator = SessionRefreshCoordinator()
        var commits = 0
        let operation: @MainActor () async throws -> StoredCredentials = {
            commits += 1
            try await Task.sleep(nanoseconds: 20_000_000)
            return StoredCredentials(accessToken: "fixture-next", refreshToken: "fixture-next-refresh")
        }
        let tasks = (0..<12).map { _ in Task {
            try await coordinator.refresh(credentials: credentials, generation: 1, operation: operation)
        } }
        for task in tasks {
            let result = try await task.value
            XCTAssertEqual(result.accessToken, "fixture-next")
        }
        _ = try await coordinator.refresh(credentials: credentials, generation: 1, operation: operation)
        XCTAssertEqual(commits, 1)
        coordinator.invalidate()
        _ = try await coordinator.refresh(credentials: credentials, generation: 2, operation: operation)
        XCTAssertEqual(commits, 2)
    }

    func testConcurrentOrdinaryFailureIsSharedButCanRetryAfterCooldown() async throws {
        var clock = Date(timeIntervalSince1970: 100)
        let coordinator = SessionRefreshCoordinator(now: { clock })
        var calls = 0
        let operation: @MainActor () async throws -> StoredCredentials = {
            calls += 1
            throw URLError(.notConnectedToInternet)
        }
        let tasks = (0..<12).map { _ in Task {
            do {
                _ = try await coordinator.refresh(credentials: credentials, generation: 1, operation: operation)
                XCTFail("Expected ordinary failure")
            } catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        } }
        for task in tasks { await task.value }
        XCTAssertEqual(calls, 1)
        clock = clock.addingTimeInterval(3)
        do { _ = try await coordinator.refresh(credentials: credentials, generation: 1, operation: operation) } catch { }
        XCTAssertEqual(calls, 2)
    }

    func testCancellingCallerDoesNotCancelAnotherCallersRenewal() async throws {
        let coordinator = SessionRefreshCoordinator()
        var commits = 0
        let operation: @MainActor () async throws -> StoredCredentials = {
            try await Task.sleep(nanoseconds: 30_000_000)
            commits += 1
            return self.credentials
        }
        let first = Task { try await coordinator.refresh(credentials: credentials, generation: 1, operation: operation) }
        await Task.yield()
        let second = Task { try await coordinator.refresh(credentials: credentials, generation: 1, operation: operation) }
        first.cancel()
        _ = try await second.value
        do { _ = try await first.value; XCTFail("Cancelled caller must not commit its UI result") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(commits, 1)
    }

    func testAccountChangeCancelsOldRenewalBeforeCommit() async throws {
        let coordinator = SessionRefreshCoordinator()
        var started = false
        var commits = 0
        let old = Task {
            try await coordinator.refresh(credentials: credentials, generation: 1) {
                started = true
                try await Task.sleep(nanoseconds: 100_000_000)
                commits += 1
                return self.credentials
            }
        }
        try await waitUntil { started }
        coordinator.invalidate()
        _ = try await coordinator.refresh(credentials: credentials, generation: 2) { self.credentials }
        do { _ = try await old.value; XCTFail("Old session must not commit") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(commits, 0)
    }

    func testRangeChangeClearsOldModelsEvenWhenNewRemoteFails() async throws {
        let service = FixtureBillingService()
        let controller = TaskUsageController(service: service) { selection in
            if selection == .preset(.yesterday) { throw URLError(.notConnectedToInternet) }
            return fixtureRemote()
        }
        controller.refreshLocalUsage()
        try await waitUntil { !controller.isLoading }
        XCTAssertEqual(controller.serverModels.count, 1)
        controller.selectedRange = .yesterday
        XCTAssertTrue(controller.serverModels.isEmpty)
        XCTAssertNil(controller.report)
        XCTAssertNil(controller.calibration)
        try await waitUntil { !controller.isLoading }
        XCTAssertTrue(controller.serverModels.isEmpty)
        XCTAssertEqual(controller.report?.totalTokens, 2)
    }

    func testOutOfOrderCancelledResponseCannotReachLedgerApply() async throws {
        let service = FixtureBillingService()
        let loader = ControlledBillingLoader()
        let controller = TaskUsageController(service: service) { try await loader.load($0) }
        controller.refreshLocalUsage()
        try await waitUntil { loader.pending["today"] != nil }
        controller.selectedRange = .yesterday
        try await waitUntil { loader.pending["yesterday"] != nil }
        loader.finish("yesterday")
        try await waitUntil { !controller.isLoading }
        loader.finish("today") // Deliberately ignores cancellation until now.
        try await Task.sleep(nanoseconds: 20_000_000)
        let applied = await service.applied
        XCTAssertEqual(applied, [.preset(.yesterday)])
        XCTAssertEqual(controller.report?.totalTokens, 2)
    }

    func testOversizedUnterminatedLineHasBoundedBufferAndRecoversOnAppend() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("icemagic-line-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("rollout-test.jsonl")
        try Data(repeating: 120, count: 12 * 1024 * 1024).write(to: url)
        let reader = CodexSessionReader()
        let incomplete = try reader.scan(url: url, fromOffset: 0)
        XCTAssertEqual(incomplete.nextOffset, 0)
        XCTAssertTrue(incomplete.wasTruncated)
        XCTAssertEqual(incomplete.malformedLines, 1)
        XCTAssertLessThanOrEqual(incomplete.peakBufferedBytes, 1_024 * 1_024 + 256 * 1024)
        let context = "\n{\"timestamp\":\"2026-09-06T01:00:00Z\",\"payload\":{\"thread_id\":\"fixture-thread\",\"thread_settings\":{\"model\":\"fixture-model\",\"cwd\":\"/tmp/fixture-project\"}}}\n"
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(context.utf8))
        try handle.close()
        let complete = try reader.scan(url: url, fromOffset: incomplete.nextOffset)
        XCTAssertEqual(complete.events.count, 1)
        XCTAssertEqual(complete.malformedLines, 1)
        XCTAssertFalse(complete.wasTruncated)
        XCTAssertLessThanOrEqual(complete.peakBufferedBytes, 1_024 * 1_024 + 256 * 1024)
        XCTAssertEqual(complete.nextOffset, UInt64(12 * 1024 * 1024 + context.utf8.count))
        XCTAssertTrue(try reader.scan(url: url, fromOffset: complete.nextOffset).events.isEmpty)
    }

    func testCancelledScannerStopsWithoutReadingFile() async throws {
        let task = Task { () throws -> CodexSessionReader.ScanResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return try CodexSessionReader().scan(url: URL(fileURLWithPath: "/nonexistent-fixture.jsonl"), fromOffset: 0)
        }
        do { _ = try await task.value; XCTFail("Expected cancellation before opening file") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testSharedHoverTrackingPreservesClickThroughAndActiveAlways() {
        let metric = MetricHoverTrackingView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        let tooltip = TooltipTrackingView(frame: metric.frame)
        for view in [metric, tooltip] {
            view.updateTrackingAreas()
            view.updateTrackingAreas()
            XCTAssertEqual(view.trackingAreas.count, 1)
            XCTAssertTrue(view.trackingAreas[0].options.contains(.activeAlways))
        }
        XCTAssertNotNil(metric.hitTest(NSPoint(x: 10, y: 10)))
        XCTAssertNil(tooltip.hitTest(NSPoint(x: 10, y: 10)))
    }

    func testRefreshKeepsOldRefreshWhenMissingButRejectsExplicitEmptyTokens() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RenewalFixtureProtocol.self]
        let api = IceMagicAPIClient(session: URLSession(configuration: configuration))
        for suffix in ["", ",\"refresh_token\":null"] {
            RenewalFixtureProtocol.configure("{\"data\":{\"access_token\":\"fixture-new\"\(suffix)}}")
            let renewed = try await api.refresh(using: "fixture-old-refresh")
            XCTAssertEqual(renewed.accessToken, "fixture-new")
            XCTAssertEqual(renewed.refreshToken, "fixture-old-refresh")
        }
        for payload in ["{\"access_token\":\"fixture-new\",\"refresh_token\":\"\"}", "{\"access_token\":\"\"}"] {
            RenewalFixtureProtocol.configure(payload)
            do { _ = try await api.refresh(using: "fixture-old-refresh"); XCTFail("Explicit empty tokens must be rejected") }
            catch { XCTAssertEqual(error as? APIError, .invalidResponse) }
        }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<1000 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Timed out waiting for fixture state")
        throw URLError(.timedOut)
    }
}

private func fixtureReport(_ selection: TaskUsageSelection) -> TaskUsageReport {
    TaskUsageReport(totalTokens: selection == .preset(.yesterday) ? 2 : 1,
                    estimatedCost: nil, unpricedTokens: 0, taskRows: [],
                    projectRows: [], modelRows: [], latestEventAt: nil, localUpdatedAt: Date())
}

private func fixtureRemote() -> RemoteBillingSnapshot {
    RemoteBillingSnapshot(pricing: nil,
        rateObservation: PricingRateObservation(multipliers: [], capturedAt: Date(), source: "fixture"),
        calibration: BillingCalibration(actualCost: 1, actualTokens: 1, updatedAt: Date(), keyName: "fixture"),
        serverModels: [ServerModelUsage(model: "fixture-model", actualCost: 1, totalTokens: 1)])
}

private actor FixtureBillingService: LocalBillingProviding {
    var applied: [TaskUsageSelection] = []

    func refresh(selection: TaskUsageSelection, now: Date, calendar: Calendar) throws -> LocalBillingUpdate {
        try Task.checkCancellation()
        return LocalBillingUpdate(summary: .init(filesScanned: 0, newEvents: 0, malformedLines: 0, truncatedFiles: 0), report: fixtureReport(selection), calibration: nil)
    }

    func apply(remote: RemoteBillingSnapshot, selection: TaskUsageSelection, now: Date, calendar: Calendar) throws -> LocalBillingUpdate {
        try Task.checkCancellation()
        applied.append(selection)
        return LocalBillingUpdate(summary: .init(filesScanned: 0, newEvents: 0, malformedLines: 0, truncatedFiles: 0), report: fixtureReport(selection), calibration: remote.calibration)
    }
}

@MainActor
private final class ControlledBillingLoader {
    var pending: [String: CheckedContinuation<RemoteBillingSnapshot, Error>] = [:]

    func load(_ selection: TaskUsageSelection) async throws -> RemoteBillingSnapshot {
        try await withCheckedThrowingContinuation { pending[selection.cacheID] = $0 }
    }

    func finish(_ key: String) { pending.removeValue(forKey: key)?.resume(returning: fixtureRemote()) }
}

private final class RenewalFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var payload = Data()

    static func configure(_ json: String) {
        lock.lock()
        defer { lock.unlock() }
        payload = Data(json.utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.url?.host == "api.icemagic.cn", request.url?.path == "/api/v1/auth/refresh", request.httpMethod == "POST" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.lock.lock()
        let data = Self.payload
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
