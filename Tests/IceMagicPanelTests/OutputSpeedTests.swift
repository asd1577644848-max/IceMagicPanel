import XCTest
@testable import IceMagicPanel

final class OutputSpeedTests: XCTestCase {
    func testBoundKeyFollowsRenameButNeverSameNameReplacementOrOtherAccount() {
        let data = Data("{\"items\":[{\"id\":42,\"name\":\"renamed\"},{\"id\":99,\"name\":\"old\"}]}".utf8)
        let renamed = OutputSpeedService.resolveKey(named: "old", boundID: "42", data: data)
        XCTAssertEqual(renamed?.id, "42")
        XCTAssertEqual(renamed?.name, "renamed")
        XCTAssertNil(OutputSpeedService.resolveKey(named: "old", boundID: "7", data: data))
        XCTAssertEqual(OutputSpeedService.resolveKey(named: "old", boundID: nil, data: data)?.id, "99")
    }

    func testBindingPersistsAcrossLaunchAndExplicitReselectionClearsIt() {
        let suite = "IceMagicPanel.BindingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var selection = OutputSpeedKeySelection(defaults: defaults)
        selection.bind(id: "42", name: "renamed", defaults: defaults)
        XCTAssertEqual(selection.revision, 0)
        var reloaded = OutputSpeedKeySelection(defaults: defaults)
        XCTAssertEqual(reloaded.keyID, "42")
        XCTAssertEqual(reloaded.name, "renamed")
        XCTAssertTrue(reloaded.select("renamed", defaults: defaults))
        XCTAssertNil(reloaded.keyID)
        XCTAssertNil(OutputSpeedKeySelection(defaults: defaults).keyID)
        XCTAssertEqual(reloaded.revision, 1)
    }

    func testSpeedKeyIgnoresNestedGroupAndUserNames() {
        for wrapper in ["items", "keys", "api_keys"] {
            let json = "{\"data\":{\"\(wrapper)\":[{\"id\":42,\"name\":\"超-专用\",\"group\":{\"id\":7,\"name\":\"超-专用\"},\"user\":{\"id\":8,\"name\":\"超-专用\"}}]}}"
            XCTAssertEqual(OutputSpeedService.uniqueKeyID(named: "超-专用", data: Data(json.utf8)), "42")
        }
        let nonKey = Data("{\"data\":{\"user\":{\"id\":7,\"name\":\"超-专用\"}}}".utf8)
        XCTAssertNil(OutputSpeedService.uniqueKeyID(named: "超-专用", data: nonKey))
        let booleanID = Data("{\"items\":[{\"id\":true,\"name\":\"超-专用\"}]}".utf8)
        XCTAssertNil(OutputSpeedService.uniqueKeyID(named: "超-专用", data: booleanID))
    }

    func testFailedSpeedHidesHistoricalValueAndBadgeUntilRecovery() {
        let now = Date()
        let snapshot = OutputSpeedSnapshot(samples: [OutputSpeedSample(id: "fixture", model: "m", date: now,
            outputTokens: 100, durationMilliseconds: 2000, transport: .webSocket)], checkedAt: now, windowComplete: true)
        for hovering in [false, true] {
            let failed = OutputSpeedPresentation(snapshot: snapshot, error: "fixture error", hovering: hovering, now: now)
            XCTAssertNil(failed.value)
            XCTAssertNil(failed.transport)
            XCTAssertEqual(failed.caption, "速度暂不可用")
            let recovered = OutputSpeedPresentation(snapshot: snapshot, error: nil, hovering: hovering, now: now)
            XCTAssertEqual(recovered.value, 50)
            XCTAssertEqual(recovered.transport, "WS")
        }
    }

    func testHoverAverageStaysAnchoredToLastRefreshBetweenPolls() {
        let checkedAt = Date(timeIntervalSince1970: 10_000)
        let sample = OutputSpeedSample(id: "fixture", model: "m", date: checkedAt.addingTimeInterval(-30),
                                       outputTokens: 100, durationMilliseconds: 2000, transport: .webSocket)
        let snapshot = OutputSpeedSnapshot(samples: [sample], checkedAt: checkedAt, windowComplete: true)
        let later = checkedAt.addingTimeInterval(1800)
        let hover = OutputSpeedPresentation(snapshot: snapshot, error: nil, hovering: true, now: later)
        XCTAssertEqual(hover.value, 50)
        XCTAssertEqual(hover.caption, "刷新前5分钟均值")
        let latest = OutputSpeedPresentation(snapshot: snapshot, error: nil, hovering: false, now: later)
        XCTAssertEqual(latest.caption, "上次查询记录")
    }

    func testSpeedKeySelectionRemembersNameAndRejectsInvalidChanges() {
        let suite = "IceMagicPanel.SpeedKeyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var selection = OutputSpeedKeySelection(defaults: defaults)
        XCTAssertEqual(selection.name, "BOM超业务专用")
        XCTAssertFalse(selection.select("BOM超业务专用", defaults: defaults))
        XCTAssertTrue(selection.select(" Mac Mini Codex ", defaults: defaults))
        XCTAssertEqual(selection.revision, 1)
        XCTAssertEqual(OutputSpeedKeySelection(defaults: defaults).name, "Mac Mini Codex")
        XCTAssertFalse(selection.select("", defaults: defaults))
        XCTAssertFalse(selection.select("bad\nname", defaults: defaults))
        XCTAssertFalse(selection.select(String(repeating: "a", count: 121), defaults: defaults))
        XCTAssertEqual(selection.revision, 1)
        XCTAssertTrue(selection.select("超-专用", defaults: defaults))
        XCTAssertEqual(selection.revision, 2)
        XCTAssertEqual(OutputSpeedKeySelection(defaults: defaults).name, "超-专用")
    }

    func testNamedSpeedKeyFailsClosedOnMissingOrAmbiguousName() {
        func keys(_ json: String) -> String? {
            OutputSpeedService.uniqueKeyID(named: "超-专用", data: Data(json.utf8))
        }
        XCTAssertEqual(keys("{\"data\":{\"items\":[{\"id\":42,\"name\":\"超-专用\"},{\"id\":7,\"name\":\"Mac Mini Codex\"}]}}"), "42")
        XCTAssertNil(keys("{\"items\":[{\"id\":7,\"name\":\"超-专用 1\"}]}"))
        XCTAssertNil(keys("{\"items\":[{\"id\":42,\"name\":\"超-专用\"},{\"id\":43,\"name\":\"超-专用\"}]}"))
        XCTAssertNil(keys("not-json"))
    }

    func testSelectedSpeedKeyFiltersUsageWithoutFallback() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SpeedFixtureProtocol.self]
        let api = IceMagicAPIClient(session: URLSession(configuration: configuration))
        let keys = Data("{\"data\":{\"items\":[{\"id\":7,\"name\":\"Mac Mini Codex\"},{\"id\":42,\"name\":\"超-专用\"}]}}".utf8)
        SpeedFixtureProtocol.configure([keys, try data([row()])])
        let (key, result) = try await OutputSpeedService(api: api, keyName: "超-专用").load(accessToken: "fixture-only", keyID: nil)
        XCTAssertEqual(key, "42")
        XCTAssertEqual(result.samples.count, 1)
        XCTAssertTrue(SpeedFixtureProtocol.paths.last!.contains("api_key_id=42"))
        SpeedFixtureProtocol.configure([Data("{\"items\":[]}".utf8)])
        do {
            _ = try await OutputSpeedService(api: api, keyName: "超-专用").load(accessToken: "fixture-only", keyID: nil)
            XCTFail("Must not fall back to another key")
        } catch { XCTAssertTrue(error is RemoteBillingError) }
        XCTAssertEqual(SpeedFixtureProtocol.paths.count, 1)
    }

    private func row(_ id: String = "r1", output: Any = 131, duration: Any = 4270,
                     date: String = "2026-10-16T11:01:51+08:00") -> [String: Any] {
        ["id": id, "api_key_id": 42, "model": "test-model", "output_tokens": output,
         "duration_ms": duration, "created_at": date, "request_type": "ws_v2", "billing_mode": "token"]
    }

    private func data(_ rows: [[String: Any]], wrapped: Bool = true) throws -> Data {
        let payload: [String: Any] = ["items": rows, "total": rows.count]
        let object: [String: Any] = wrapped ? ["data": payload] : payload
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testWebsiteFormulaIncludesFirstTokenWaitAndSupportsWrappers() throws {
        var first = row()
        first["first_token_ms"] = 1460
        let wrapped = try OutputSpeedParser.page(data([first]), keyID: "42")
        let direct = try OutputSpeedParser.page(data([first], wrapped: false), keyID: "42")
        XCTAssertEqual(wrapped.samples, direct.samples)
        XCTAssertEqual(wrapped.samples[0].tokensPerSecond, 30.6791569, accuracy: 0.00001)
        let short = try OutputSpeedParser.page(data([row(output: "21", duration: "3510")]), keyID: "42")
        XCTAssertEqual(short.samples[0].tokensPerSecond, 5.982905, accuracy: 0.00001)
        // NSNumber(1) is a number, not a JSON boolean.
        XCTAssertEqual(try OutputSpeedParser.page(data([row(output: 1)]), keyID: "42").samples.count, 1)
    }

    func testInvalidAndUnsupportedRequestsNeverEnterSpeed() throws {
        var rows = [row(output: 0), row(duration: 0), row(output: -1), row(duration: "nan"), row(output: true)]
        for (field, value) in [("image_count", 1 as Any), ("image_output_tokens", 1 as Any),
                               ("billing_mode", "image" as Any), ("billing_mode", "video" as Any),
                               ("request_type", "unknown" as Any), ("status_code", 500 as Any),
                               ("cancelled", true as Any), ("success", false as Any)] {
            var invalid = row()
            invalid[field] = value
            rows.append(invalid)
        }
        XCTAssertTrue(try OutputSpeedParser.page(data(rows), keyID: "42").samples.isEmpty)
    }

    func testWrongKeyAndSchemaFailClosed() throws {
        XCTAssertThrowsError(try OutputSpeedParser.page(data([row()]), keyID: "99"))
        XCTAssertThrowsError(try OutputSpeedParser.page(Data("{\"data\":{}}".utf8), keyID: "42"))
        var nested = row()
        nested.removeValue(forKey: "api_key_id")
        nested["api_key"] = ["id": 42, "name": "Mac Mini Codex"]
        XCTAssertEqual(try OutputSpeedParser.page(data([nested]), keyID: "42").samples.count, 1)
    }

    func testTransportUsesServerTypeAndAverageMarksMixedSamples() throws {
        XCTAssertEqual(OutputTransport.resolve(requestType: "ws_v2", stream: true), .webSocket)
        XCTAssertEqual(OutputTransport.resolve(requestType: "stream", stream: false), .stream)
        XCTAssertEqual(OutputTransport.resolve(requestType: nil, stream: true), .stream)
        XCTAssertEqual(OutputTransport.resolve(requestType: nil, stream: nil), .unknown)
        XCTAssertEqual(OutputTransport.resolve(requestType: "new-type", stream: true), .unknown)
        var streaming = row("r2")
        streaming["request_type"] = "stream"
        let page = try OutputSpeedParser.page(data([row(), streaming]), keyID: "42")
        XCTAssertEqual(page.samples.map(\.transport), [.webSocket, .stream])
        let now = OutputSpeedParser.parseDate("2026-10-16T11:02:00+08:00")!
        let mixed = OutputSpeedSnapshot(samples: page.samples, checkedAt: now, windowComplete: true)
        XCTAssertEqual(mixed.averageTransport(now: now), "混合")
        XCTAssertEqual(OutputSpeedSnapshot(samples: [page.samples[0]], checkedAt: now, windowComplete: true).averageTransport(now: now), "WS")
        XCTAssertNil(mixed.averageTransport(now: now.addingTimeInterval(301)))
    }

    func testWeightedAverageUsesOnlyRollingFiveMinutesNotArithmeticMean() {
        let now = Date(timeIntervalSince1970: 10000)
        let samples = [
            OutputSpeedSample(id: "a", model: "m", date: now.addingTimeInterval(-300), outputTokens: 10, durationMilliseconds: 1000),
            OutputSpeedSample(id: "b", model: "m", date: now, outputTokens: 90, durationMilliseconds: 3000),
            OutputSpeedSample(id: "old", model: "m", date: now.addingTimeInterval(-301), outputTokens: 9999, durationMilliseconds: 1000),
            OutputSpeedSample(id: "future", model: "m", date: now.addingTimeInterval(1), outputTokens: 9999, durationMilliseconds: 1000)
        ]
        let snapshot = OutputSpeedSnapshot(samples: samples, checkedAt: now, windowComplete: true)
        XCTAssertEqual(snapshot.average(now: now), 25)
        XCTAssertEqual(snapshot.latest(now: now)?.id, "b")
        XCTAssertNil(snapshot.average(now: now.addingTimeInterval(301)))
        XCTAssertEqual(snapshot.latest(now: now.addingTimeInterval(301))?.id, "b")
        XCTAssertNil(OutputSpeedSnapshot(samples: samples, checkedAt: now, windowComplete: false).average(now: now))
    }

    func testTimezoneAcrossMidnightAndBoundedQuery() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 16, hour: 0, minute: 1))!
        let path = OutputSpeedService.path(keyID: "42", page: 2, now: now, calendar: calendar)
        let query = URLComponents(string: path)!.queryItems!
        let values = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value!) })
        XCTAssertEqual(values["start_date"], "2026-10-15")
        XCTAssertEqual(values["end_date"], "2026-10-16")
        XCTAssertEqual(values["api_key_id"], "42")
        XCTAssertEqual(values["page_size"], "10")
        XCTAssertEqual(values["page"], "2")
        XCTAssertEqual(values["sort_order"], "desc")
        XCTAssertEqual(OutputSpeedParser.parseDate("2026-10-15T16:01:00.000Z"), now)
        XCTAssertEqual(OutputSpeedParser.parseDate("2026-10-16T00:01:00+08:00"), now)
    }

    func testIncompleteTimestampIsExplicitAndEmptyIsValid() throws {
        let page = try OutputSpeedParser.page(data([row(date: "invalid")]), keyID: "42")
        XCTAssertFalse(page.allDatesValid)
        XCTAssertTrue(page.samples.isEmpty)
        let empty = try OutputSpeedParser.page(data([]), keyID: "42")
        XCTAssertTrue(empty.allDatesValid)
        XCTAssertEqual(empty.total, 0)
    }

    func testServiceResolvesOnlyNamedKeyDeduplicatesAndBoundsPagination() async throws {
        let now = OutputSpeedParser.parseDate("2026-10-16T11:02:00+08:00")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SpeedFixtureProtocol.self]
        let api = IceMagicAPIClient(session: URLSession(configuration: configuration))
        let keys = Data("{\"data\":{\"items\":[{\"id\":7,\"name\":\"other-device\"},{\"id\":42,\"name\":\"Mac Mini Codex\"}]}}".utf8)
        let page = try JSONSerialization.data(withJSONObject: ["data": ["items": [row()], "total": 500]])
        SpeedFixtureProtocol.configure([keys, page, page])
        let (key, snapshot) = try await OutputSpeedService(api: api).load(accessToken: "fixture-only", keyID: nil, now: now)
        XCTAssertEqual(key, "42")
        XCTAssertEqual(snapshot.samples.count, 1)
        XCTAssertFalse(snapshot.windowComplete)
        XCTAssertNil(snapshot.average(now: now))
        let paths = SpeedFixtureProtocol.paths
        XCTAssertEqual(paths.count, 3)
        XCTAssertEqual(paths.first, "/api/v1/keys")
        XCTAssertTrue(paths.dropFirst().allSatisfy { $0.contains("api_key_id=42") && $0.contains("page_size=10") })
        XCTAssertTrue(paths.last!.contains("page=2&"))

        let covered = try JSONSerialization.data(withJSONObject: ["data": [
            "items": [row(), row("old", date: "2026-10-16T10:56:59+08:00")], "total": 500
        ]])
        SpeedFixtureProtocol.configure([covered])
        let (_, complete) = try await OutputSpeedService(api: api).load(accessToken: "fixture-only", keyID: "42", now: now)
        XCTAssertTrue(complete.windowComplete)
        XCTAssertEqual(complete.recentSamples(now: now).map(\.id), ["r1"])
        XCTAssertEqual(SpeedFixtureProtocol.paths.count, 1)

        SpeedFixtureProtocol.configure([try data([])])
        let (_, empty) = try await OutputSpeedService(api: api).load(accessToken: "fixture-only", keyID: "42", now: now)
        XCTAssertTrue(empty.windowComplete)
        XCTAssertNil(empty.latest(now: now))
        XCTAssertEqual(SpeedFixtureProtocol.paths.count, 1)

        SpeedFixtureProtocol.configure([Data("{}".utf8)], status: 401)
        do {
            _ = try await OutputSpeedService(api: api).load(accessToken: "fixture-only", keyID: "42", now: now)
            XCTFail("401 must fail without credential renewal")
        } catch { XCTAssertEqual(error as? APIError, .unauthorized) }
        XCTAssertEqual(SpeedFixtureProtocol.paths.count, 1)
    }
}

private final class SpeedFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [Data] = []
    private static var requests: [String] = []
    private static var status = 200
    static var paths: [String] { lock.lock(); defer { lock.unlock() }; return requests }
    static func configure(_ values: [Data], status: Int = 200) {
        lock.lock(); defer { lock.unlock() }
        responses = values; requests = []; self.status = status
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request.url!.path + (request.url!.query.map { "?" + $0 } ?? ""))
        let data = Self.responses.isEmpty ? nil : Self.responses.removeFirst()
        let status = Self.status
        Self.lock.unlock()
        guard let data else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
