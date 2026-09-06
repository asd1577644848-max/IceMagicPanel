import Foundation
import SQLite3

final class LocalUsageStore {
    struct ScanSummary: Equatable {
        let filesScanned: Int
        let newEvents: Int
        let malformedLines: Int
        let truncatedFiles: Int
    }

    private var database: OpaquePointer?
    private let reader = CodexSessionReader()

    init(databaseURL: URL = LocalUsageStore.defaultDatabaseURL()) throws {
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

    func scanSessions(rootURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions", isDirectory: true)) throws -> ScanSummary {
        guard FileManager.default.fileExists(atPath: rootURL.path) else {
            return ScanSummary(filesScanned: 0, newEvents: 0, malformedLines: 0, truncatedFiles: 0)
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let files = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])?
            .compactMap { $0 as? URL }
            .filter { $0.lastPathComponent.hasPrefix("rollout-") && $0.pathExtension == "jsonl" }
            .sorted { $0.path < $1.path } ?? []

        var scanned = 0
        var inserted = 0
        var malformed = 0
        var truncated = 0
        var highWaterCache: [String: TokenBreakdown] = [:]
        var contextCache: [String: (model: String, projectPath: String)] = [:]

        for file in files {
            let offset = try storedOffset(for: file.path)
            let result = try reader.scan(url: file, fromOffset: offset)
            guard result.nextOffset != offset || !result.events.isEmpty || result.wasTruncated else { continue }
            try execute("BEGIN IMMEDIATE")
            do {
                for event in result.events {
                    switch event {
                    case .context(let context):
                        try saveContext(context)
                        contextCache[context.threadID] = (context.model, context.projectPath)
                    case .snapshot(let snapshot):
                        let didInsert = try apply(
                            snapshot: snapshot,
                            highWaterCache: &highWaterCache,
                            contextCache: &contextCache
                        )
                        if didInsert { inserted += 1 }
                    }
                }
                try saveOffset(result.nextOffset, for: file.path)
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
            scanned += 1
            malformed += result.malformedLines
            if result.wasTruncated { truncated += 1 }
        }
        return ScanSummary(filesScanned: scanned, newEvents: inserted, malformedLines: malformed, truncatedFiles: truncated)
    }

    func report(for range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws -> TaskUsageReport {
        let interval = range.interval(now: now, calendar: calendar)
        let sql: String
        let bindings: [SQLiteValue]
        if let interval {
            sql = "SELECT thread_id, model, project_path, total_tokens, estimated_cost, occurred_at FROM usage_ledger WHERE occurred_at >= ? AND occurred_at < ? ORDER BY occurred_at ASC"
            bindings = [.double(interval.start.timeIntervalSince1970), .double(interval.end.timeIntervalSince1970)]
        } else {
            sql = "SELECT thread_id, model, project_path, total_tokens, estimated_cost, occurred_at FROM usage_ledger ORDER BY occurred_at ASC"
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

        try query(sql, bindings) { row in
            let threadID = row.string("thread_id") ?? "unknown"
            let modelName = row.string("model")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "未知模型"
            let projectPath = row.string("project_path")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "未知项目"
            let tokens = row.int64("total_tokens") ?? 0
            let cost = row.string("estimated_cost").flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
            let occurredAt = row.double("occurred_at").map(Date.init(timeIntervalSince1970:))
            totalTokens += tokens
            if let cost { estimated += cost; hasEstimated = true } else { unpriced += tokens }
            if let occurredAt, latest.map({ occurredAt > $0 }) ?? true { latest = occurredAt }

            accumulate(&task, key: threadID, title: "任务 \(String(threadID.prefix(8)))", detail: modelName, tokens: tokens, cost: cost)
            let projectTitle = projectPath == "未知项目" ? projectPath : URL(fileURLWithPath: projectPath).lastPathComponent
            accumulate(&project, key: projectPath, title: projectTitle, detail: projectPath, tokens: tokens, cost: cost)
            accumulate(&model, key: modelName, title: modelName, detail: "模型", tokens: tokens, cost: cost)
        }

        return TaskUsageReport(
            totalTokens: totalTokens,
            estimatedCost: hasEstimated ? estimated : nil,
            unpricedTokens: unpriced,
            taskRows: rankRows(from: task),
            projectRows: rankRows(from: project),
            modelRows: rankRows(from: model),
            latestEventAt: latest,
            localUpdatedAt: Date()
        )
    }

    func savePricingRules(_ rules: [ModelPricingRule]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            for rule in rules {
                try run(
                    "INSERT INTO pricing_rules(model, input_price, cache_read_price, cache_write_price, output_price, account_multiplier, source_multiplier, captured_at, version) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    [.text(rule.model), .text(decimalText(rule.inputPricePerMillion)), .text(decimalText(rule.cacheReadPricePerMillion)), .text(decimalText(rule.cacheWritePricePerMillion)), .text(decimalText(rule.outputPricePerMillion)), .text(decimalText(rule.accountMultiplier)), rule.sourceMultiplier.map { .text(decimalText($0)) } ?? .null, .double(rule.capturedAt.timeIntervalSince1970), .text(rule.version)]
                )
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    // Pricing is written once for records that have not yet been priced. It never overwrites a ledger value.
    func priceUnpricedLedger(with rules: [ModelPricingRule]) throws -> Int {
        let byModel = Dictionary(uniqueKeysWithValues: rules.map { ($0.model.lowercased(), $0) })
        var updated = 0
        try query("SELECT event_id, model, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens FROM usage_ledger WHERE estimated_cost IS NULL", []) { row in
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
            try run("UPDATE usage_ledger SET estimated_cost = ?, pricing_version = ? WHERE event_id = ? AND estimated_cost IS NULL", [.text(decimalText(rule.estimate(for: usage))), .text(rule.version), .text(eventID)])
            updated += Int(sqlite3_changes(database))
        }
        return updated
    }

    func saveCalibration(_ calibration: BillingCalibration, for range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws {
        let interval = range.interval(now: now, calendar: calendar)
        let start = interval?.start.timeIntervalSince1970 ?? 0
        let end = interval?.end.timeIntervalSince1970 ?? 0
        try run(
            "INSERT INTO billing_calibrations(range_id, range_start, range_end, actual_cost, actual_tokens, updated_at, key_name) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(range_id, range_start, range_end) DO UPDATE SET actual_cost=excluded.actual_cost, actual_tokens=excluded.actual_tokens, updated_at=excluded.updated_at, key_name=excluded.key_name",
            [.text(range.rawValue), .double(start), .double(end), .text(decimalText(calibration.actualCost)), calibration.actualTokens.map(SQLiteValue.int) ?? .null, .double(calibration.updatedAt.timeIntervalSince1970), .text(calibration.keyName)]
        )
    }

    func calibration(for range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws -> BillingCalibration? {
        let interval = range.interval(now: now, calendar: calendar)
        let start = interval?.start.timeIntervalSince1970 ?? 0
        let end = interval?.end.timeIntervalSince1970 ?? 0
        var result: BillingCalibration?
        try query(
            "SELECT actual_cost, actual_tokens, updated_at, key_name FROM billing_calibrations WHERE range_id = ? AND range_start = ? AND range_end = ?",
            [.text(range.rawValue), .double(start), .double(end)]
        ) { row in
            guard let rawCost = row.string("actual_cost"),
                  let cost = Decimal(string: rawCost, locale: Locale(identifier: "en_US_POSIX")),
                  let updatedAt = row.double("updated_at").map(Date.init(timeIntervalSince1970:)),
                  let keyName = row.string("key_name") else { return }
            result = BillingCalibration(actualCost: cost, actualTokens: row.int64("actual_tokens"), updatedAt: updatedAt, keyName: keyName)
        }
        return result
    }

    private func apply(
        snapshot: CodexUsageSnapshot,
        highWaterCache: inout [String: TokenBreakdown],
        contextCache: inout [String: (model: String, projectPath: String)]
    ) throws -> Bool {
        let prior = try highWaterCache[snapshot.threadID] ?? loadHighWater(snapshot.threadID)
        highWaterCache[snapshot.threadID] = prior
        guard let delta = snapshot.threadUsage.delta(from: prior), delta.total > 0 else { return false }
        let context = try contextCache[snapshot.threadID] ?? loadContext(snapshot.threadID)
        contextCache[snapshot.threadID] = context
        let model = context?.model ?? "未知模型"
        let projectPath = context?.projectPath ?? "未知项目"
        let eventID = CodexSessionReader.eventID(for: snapshot)
        try run(
            "INSERT OR IGNORE INTO usage_ledger(event_id, thread_id, turn_id, response_id, model, project_path, occurred_at, source_path, source_ordinal, input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens, reasoning_output_tokens, total_tokens) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [.text(eventID), .text(snapshot.threadID), .text(snapshot.turnID), .text(snapshot.responseID), .text(model), .text(projectPath), .double(snapshot.timestamp.timeIntervalSince1970), .text(snapshot.sourcePath), .int(snapshot.ordinal), .int(delta.input), .int(delta.cachedInput), .int(delta.cacheWriteInput), .int(delta.output), .int(delta.reasoningOutput), .int(delta.total)]
        )
        guard sqlite3_changes(database) == 1 else { return false }
        try saveHighWater(snapshot.threadUsage, threadID: snapshot.threadID)
        highWaterCache[snapshot.threadID] = snapshot.threadUsage
        return true
    }

    private func createSchema() throws {
        try execute("CREATE TABLE IF NOT EXISTS session_files(path TEXT PRIMARY KEY, scan_offset INTEGER NOT NULL DEFAULT 0)")
        try execute("CREATE TABLE IF NOT EXISTS thread_context(thread_id TEXT PRIMARY KEY, model TEXT NOT NULL, project_path TEXT NOT NULL, ordinal INTEGER NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS thread_high_water(thread_id TEXT PRIMARY KEY, input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL, cache_write_input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL, reasoning_output_tokens INTEGER NOT NULL, total_tokens INTEGER NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS usage_ledger(event_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, turn_id TEXT NOT NULL, response_id TEXT NOT NULL, model TEXT NOT NULL, project_path TEXT NOT NULL, occurred_at REAL NOT NULL, source_path TEXT NOT NULL, source_ordinal INTEGER NOT NULL, input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL, cache_write_input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL, reasoning_output_tokens INTEGER NOT NULL, total_tokens INTEGER NOT NULL, estimated_cost TEXT, pricing_version TEXT)")
        try execute("CREATE INDEX IF NOT EXISTS usage_ledger_time ON usage_ledger(occurred_at)")
        try execute("CREATE INDEX IF NOT EXISTS usage_ledger_thread ON usage_ledger(thread_id)")
        try execute("CREATE TABLE IF NOT EXISTS pricing_rules(id INTEGER PRIMARY KEY AUTOINCREMENT, model TEXT NOT NULL, input_price TEXT NOT NULL, cache_read_price TEXT NOT NULL, cache_write_price TEXT NOT NULL, output_price TEXT NOT NULL, account_multiplier TEXT NOT NULL, source_multiplier TEXT, captured_at REAL NOT NULL, version TEXT NOT NULL)")
        // Existing local development databases may predate the source multiplier.
        try? execute("ALTER TABLE pricing_rules ADD COLUMN source_multiplier TEXT")
        try execute("CREATE TABLE IF NOT EXISTS billing_calibrations(range_id TEXT NOT NULL, range_start REAL NOT NULL, range_end REAL NOT NULL, actual_cost TEXT NOT NULL, actual_tokens INTEGER, updated_at REAL NOT NULL, key_name TEXT NOT NULL, PRIMARY KEY(range_id, range_start, range_end))")
    }

    private func saveContext(_ context: CodexThreadContext) throws {
        try run("INSERT INTO thread_context(thread_id, model, project_path, ordinal) VALUES (?, ?, ?, ?) ON CONFLICT(thread_id) DO UPDATE SET model=excluded.model, project_path=excluded.project_path, ordinal=excluded.ordinal WHERE excluded.ordinal >= thread_context.ordinal", [.text(context.threadID), .text(context.model), .text(context.projectPath), .int(context.ordinal)])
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

    private func storedOffset(for path: String) throws -> UInt64 {
        var offset: UInt64 = 0
        try query("SELECT scan_offset FROM session_files WHERE path = ?", [.text(path)]) { row in offset = UInt64(max(0, row.int64("scan_offset") ?? 0)) }
        return offset
    }

    private func saveOffset(_ offset: UInt64, for path: String) throws {
        try run("INSERT INTO session_files(path, scan_offset) VALUES (?, ?) ON CONFLICT(path) DO UPDATE SET scan_offset=excluded.scan_offset", [.text(path), .int(Int64(offset))])
    }

    private func accumulate(_ groups: inout [String: RankAccumulator], key: String, title: String, detail: String, tokens: Int64, cost: Decimal?) {
        var value = groups[key] ?? RankAccumulator(title: title, detail: detail)
        value.tokens += tokens
        if let cost { value.cost += cost; value.hasCost = true } else { value.unpricedTokens += tokens }
        groups[key] = value
    }

    private func rankRows(from groups: [String: RankAccumulator]) -> [BillingRankRow] {
        groups.map { key, value in BillingRankRow(id: key, title: value.title, detail: value.detail, tokens: value.tokens, estimatedCost: value.hasCost ? value.cost : nil, unpricedTokens: value.unpricedTokens) }
            .sorted { ($0.estimatedCost ?? 0) == ($1.estimatedCost ?? 0) ? $0.tokens > $1.tokens : ($0.estimatedCost ?? 0) > ($1.estimatedCost ?? 0) }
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
    let title: String
    let detail: String
    var tokens: Int64 = 0
    var cost: Decimal = 0
    var hasCost = false
    var unpricedTokens: Int64 = 0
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
    case sqlite(message: String)
}

private func sqliteTransient() -> sqlite3_destructor_type {
    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
