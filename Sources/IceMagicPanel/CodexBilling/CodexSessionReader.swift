import Foundation
import CryptoKit

struct CodexSessionReader {
    private static let readChunkBytes = 256 * 1024
    private static let largestProcessableLineBytes = 1_024 * 1_024
    private static let tokenUsageMarker = Data("\"thread_token_usage\"".utf8)
    private static let threadSettingsMarker = Data("\"thread_settings\"".utf8)
    private static let legacyTokenCountMarker = Data("\"token_count\"".utf8)
    private static let sessionMetaMarker = Data("\"session_meta\"".utf8)
    private static let turnContextMarker = Data("\"turn_context\"".utf8)

    private struct LegacySessionState {
        var threadID: String?
        var model: String?
        var projectPath: String?

        init(sourceURL: URL, knownThreadID: String?) {
            if let knownThreadID, !knownThreadID.isEmpty {
                threadID = knownThreadID
                return
            }
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            let candidate = String(stem.suffix(36))
            threadID = UUID(uuidString: candidate) == nil ? nil : candidate
        }
    }

    struct ScanResult {
        let events: [CodexSessionEvent]
        let nextOffset: UInt64
        let malformedLines: Int
        let wasTruncated: Bool
        let peakBufferedBytes: Int
    }

    func scan(url: URL, fromOffset storedOffset: UInt64, knownThreadID: String? = nil) throws -> ScanResult {
        try Task.checkCancellation()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let byteCount = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let offset = min(storedOffset, byteCount)
        var wasTruncated = storedOffset > byteCount
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        var events: [CodexSessionEvent] = []
        var malformed = 0
        var completedOffset = offset
        var pending = Data()
        var skippedLineBytes: UInt64 = 0
        var peakBufferedBytes = 0
        var legacyState = LegacySessionState(sourceURL: url, knownThreadID: knownThreadID)

        // Session files can contain multi-gigabyte model output. Only the two
        // small event shapes below affect the ledger, so avoid decoding every
        // unrelated JSON line and never load an entire rollout into memory.
        while let chunk = try handle.read(upToCount: Self.readChunkBytes), !chunk.isEmpty {
            try Task.checkCancellation()
            pending.append(chunk)
            peakBufferedBytes = max(peakBufferedBytes, pending.count)
            while let newline = pending.firstIndex(of: 0x0A) {
                let lineLength = pending.distance(from: pending.startIndex, to: newline)
                let line = pending.prefix(upTo: newline)
                let recordOffset = completedOffset
                pending.removeSubrange(...newline)
                completedOffset += skippedLineBytes + UInt64(lineLength + 1)
                let oversized = skippedLineBytes > 0 || lineLength > Self.largestProcessableLineBytes
                skippedLineBytes = 0

                guard !oversized else {
                    malformed += 1
                    continue
                }
                guard !line.isEmpty else { continue }
                let lineData = Data(line)
                guard shouldInspect(lineData) else {
                    continue
                }
                guard let root = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    malformed += 1
                    continue
                }
                guard let parsedEvents = parse(
                    root: root,
                    sourcePath: url.path,
                    sourceRecordOffset: recordOffset,
                    legacyState: &legacyState
                ) else {
                    malformed += 1
                    continue
                }
                events.append(contentsOf: parsedEvents)
            }
            // Once a line exceeds the cap, retain only its byte count until
            // the next newline. Never buffer the rest of a huge model reply.
            if skippedLineBytes > 0 || pending.count > Self.largestProcessableLineBytes {
                skippedLineBytes += UInt64(pending.count)
                pending.removeAll(keepingCapacity: false)
            }
        }

        if skippedLineBytes > 0 {
            // Leave offset at the start of this incomplete line so appending
            // its newline later cannot create an invalid event boundary.
            return ScanResult(events: events, nextOffset: completedOffset, malformedLines: malformed + 1, wasTruncated: true, peakBufferedBytes: peakBufferedBytes)
        }

        // JSONL writers are allowed to omit the final newline after a complete
        // record. Decode that final record before deciding whether it is safe
        // to advance: an incomplete JSON prefix may not yet contain either
        // marker, but can become a token event when the writer appends to it.
        if !pending.isEmpty {
            guard pending.count <= Self.largestProcessableLineBytes else {
                malformed += 1
                wasTruncated = true
                return ScanResult(events: events, nextOffset: completedOffset, malformedLines: malformed, wasTruncated: wasTruncated, peakBufferedBytes: peakBufferedBytes)
            }
            let lineData = pending
            guard let root = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                wasTruncated = true
                return ScanResult(events: events, nextOffset: completedOffset, malformedLines: malformed, wasTruncated: wasTruncated, peakBufferedBytes: peakBufferedBytes)
            }
            if shouldInspect(lineData),
               let parsedEvents = parse(
                   root: root,
                   sourcePath: url.path,
                   sourceRecordOffset: completedOffset,
                   legacyState: &legacyState
               ) {
                events.append(contentsOf: parsedEvents)
            }
            completedOffset += UInt64(lineData.count)
        }
        return ScanResult(events: events, nextOffset: completedOffset, malformedLines: malformed, wasTruncated: wasTruncated, peakBufferedBytes: peakBufferedBytes)
    }

    private func shouldInspect(_ line: Data) -> Bool {
        [
            Self.tokenUsageMarker,
            Self.threadSettingsMarker,
            Self.legacyTokenCountMarker,
            Self.sessionMetaMarker,
            Self.turnContextMarker
        ].contains { line.range(of: $0) != nil }
    }

    private func parse(
        root: [String: Any],
        sourcePath: String,
        sourceRecordOffset: UInt64,
        legacyState: inout LegacySessionState
    ) -> [CodexSessionEvent]? {
        guard let timestamp = parseDate(root["timestamp"] as? String) else { return nil }
        let ordinal = integer(root["ordinal"]) ?? 0
        var events: [CodexSessionEvent] = []
        parseLegacy(
            root: root,
            timestamp: timestamp,
            sourcePath: sourcePath,
            sourceRecordOffset: sourceRecordOffset,
            state: &legacyState,
            events: &events
        )
        visit(root, timestamp: timestamp, ordinal: ordinal, sourcePath: sourcePath, events: &events)
        return events
    }

    private func parseLegacy(
        root: [String: Any],
        timestamp: Date,
        sourcePath: String,
        sourceRecordOffset: UInt64,
        state: inout LegacySessionState,
        events: inout [CodexSessionEvent]
    ) {
        guard let type = root["type"] as? String,
              let payload = root["payload"] as? [String: Any] else { return }

        if type == "session_meta" {
            if let threadID = payload["id"] as? String, !threadID.isEmpty {
                state.threadID = threadID
            }
            if let projectPath = payload["cwd"] as? String, !projectPath.isEmpty {
                state.projectPath = projectPath
            }
            return
        }

        if type == "turn_context" {
            if let model = payload["model"] as? String, !model.isEmpty {
                state.model = model
            }
            if let projectPath = payload["cwd"] as? String, !projectPath.isEmpty {
                state.projectPath = projectPath
            }
            if let threadID = state.threadID,
               let model = state.model,
               let projectPath = state.projectPath {
                events.append(.context(CodexThreadContext(
                    threadID: threadID,
                    model: model,
                    projectPath: projectPath,
                    timestamp: timestamp,
                    ordinal: Int64(sourceRecordOffset)
                )))
            }
            return
        }

        guard type == "event_msg",
              payload["type"] as? String == "token_count",
              let info = payload["info"] as? [String: Any],
              let totalUsage = info["total_token_usage"] as? [String: Any],
              let usage = TokenBreakdown(dictionary: totalUsage),
              let threadID = state.threadID else { return }

        let recordID = "legacy:\(sourcePath):\(sourceRecordOffset)"
        events.append(.snapshot(CodexUsageSnapshot(
            threadID: threadID,
            turnID: recordID,
            responseID: recordID,
            timestamp: timestamp,
            ordinal: Int64(sourceRecordOffset),
            threadUsage: usage,
            sourcePath: sourcePath
        )))
    }

    private func visit(_ value: Any, timestamp: Date, ordinal: Int64, sourcePath: String, events: inout [CodexSessionEvent]) {
        if let dictionary = value as? [String: Any] {
            if let settings = dictionary["thread_settings"] as? [String: Any],
               let threadID = dictionary["thread_id"] as? String,
               let model = settings["model"] as? String,
               let cwd = settings["cwd"] as? String,
               !threadID.isEmpty, !model.isEmpty, !cwd.isEmpty {
                events.append(.context(CodexThreadContext(
                    threadID: threadID,
                    model: model,
                    projectPath: cwd,
                    timestamp: timestamp,
                    ordinal: ordinal
                )))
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
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractionalFormatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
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
