import Foundation
import CryptoKit

struct CodexSessionReader {
    struct ScanResult {
        let events: [CodexSessionEvent]
        let nextOffset: UInt64
        let malformedLines: Int
        let wasTruncated: Bool
    }

    func scan(url: URL, fromOffset storedOffset: UInt64) throws -> ScanResult {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let byteCount = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let offset = min(storedOffset, byteCount)
        let wasTruncated = storedOffset > byteCount
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let data = try handle.readToEnd() ?? Data()
        guard let lastNewline = data.lastIndex(of: 0x0A) else {
            return ScanResult(events: [], nextOffset: offset, malformedLines: 0, wasTruncated: wasTruncated)
        }
        let completed = data[...lastNewline]
        let nextOffset = offset + UInt64(completed.count)
        guard let text = String(data: completed, encoding: .utf8) else {
            return ScanResult(events: [], nextOffset: nextOffset, malformedLines: 1, wasTruncated: wasTruncated)
        }

        var events: [CodexSessionEvent] = []
        var malformed = 0
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = rawLine.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                malformed += 1
                continue
            }
            events.append(contentsOf: parse(root: root, sourcePath: url.path))
        }
        return ScanResult(events: events, nextOffset: nextOffset, malformedLines: malformed, wasTruncated: wasTruncated)
    }

    private func parse(root: [String: Any], sourcePath: String) -> [CodexSessionEvent] {
        let timestamp = parseDate(root["timestamp"] as? String) ?? Date(timeIntervalSince1970: 0)
        let ordinal = integer(root["ordinal"]) ?? 0
        var events: [CodexSessionEvent] = []
        visit(root, timestamp: timestamp, ordinal: ordinal, sourcePath: sourcePath, events: &events)
        return events
    }

    private func visit(_ value: Any, timestamp: Date, ordinal: Int64, sourcePath: String, events: inout [CodexSessionEvent]) {
        if let dictionary = value as? [String: Any] {
            if let settings = dictionary["thread_settings"] as? [String: Any],
               let threadID = dictionary["thread_id"] as? String,
               let model = settings["model"] as? String,
               let cwd = settings["cwd"] as? String,
               !threadID.isEmpty, !model.isEmpty, !cwd.isEmpty {
                events.append(.context(CodexThreadContext(threadID: threadID, model: model, projectPath: cwd, ordinal: ordinal)))
            }
            if let threadID = dictionary["thread_id"] as? String,
               let turnID = dictionary["turn_id"] as? String,
               let responseID = dictionary["response_id"] as? String,
               let threadUsageDictionary = dictionary["thread_token_usage"] as? [String: Any],
               let threadUsage = TokenBreakdown(dictionary: threadUsageDictionary),
               !threadID.isEmpty, !turnID.isEmpty, !responseID.isEmpty {
                events.append(.snapshot(CodexUsageSnapshot(
                    threadID: threadID,
                    turnID: turnID,
                    responseID: responseID,
                    timestamp: timestamp,
                    ordinal: ordinal,
                    threadUsage: threadUsage,
                    sourcePath: sourcePath
                )))
                return
            }
            for child in dictionary.values {
                visit(child, timestamp: timestamp, ordinal: ordinal, sourcePath: sourcePath, events: &events)
            }
        } else if let array = value as? [Any] {
            for child in array {
                visit(child, timestamp: timestamp, ordinal: ordinal, sourcePath: sourcePath, events: &events)
            }
        }
    }

    private func parseDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return ISO8601DateFormatter().date(from: value)
    }

    private func integer(_ value: Any?) -> Int64? {
        if let value = value as? NSNumber { return value.int64Value }
        if let value = value as? String { return Int64(value) }
        return nil
    }

    static func eventID(for snapshot: CodexUsageSnapshot) -> String {
        let fingerprint = [
            snapshot.threadID,
            snapshot.turnID,
            snapshot.responseID,
            String(snapshot.threadUsage.input),
            String(snapshot.threadUsage.cachedInput),
            String(snapshot.threadUsage.cacheWriteInput),
            String(snapshot.threadUsage.output),
            String(snapshot.threadUsage.reasoningOutput),
            String(snapshot.threadUsage.total)
        ].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(fingerprint.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
