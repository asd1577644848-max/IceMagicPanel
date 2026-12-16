import Foundation

// The local Codex session index exposes only ID, title, and update time. The
// panel reads no prompts, task bodies, credentials, or Codex app databases.
enum CodexTaskTitleIndex {
    private struct Entry: Decodable {
        let id: String
        let threadName: String

        enum CodingKeys: String, CodingKey {
            case id
            case threadName = "thread_name"
        }
    }

    static func defaultURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/session_index.jsonl", isDirectory: false)
    }

    static func load(from url: URL = defaultURL()) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var titles = [String: String]()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8)) else { continue }
            let threadID = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = entry.threadName
                .components(separatedBy: .controlCharacters)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !threadID.isEmpty, !title.isEmpty else { continue }
            titles[threadID] = String(title.prefix(120))
        }
        return titles
    }
}
