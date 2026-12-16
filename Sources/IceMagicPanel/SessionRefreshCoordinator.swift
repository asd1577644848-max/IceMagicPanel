import Foundation

/// One renewal/commit for all callers using the same access token in a session.
/// Completed success is reused by late 401s. Ordinary failures are shared for
/// a short cooldown, not permanently cached. Cancelling a caller does not
/// cancel renewal needed by another caller; changing accounts does.
@MainActor
final class SessionRefreshCoordinator {
    private struct Flight {
        let id = UUID()
        let generation: Int
        let accessToken: String
        let task: Task<StoredCredentials, Error>
        var failedAt: Date?
    }

    private var flight: Flight?
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    func invalidate() {
        flight?.task.cancel()
        flight = nil
    }

    func refresh(
        credentials: StoredCredentials,
        generation: Int,
        operation: @escaping @MainActor () async throws -> StoredCredentials
    ) async throws -> StoredCredentials {
        try Task.checkCancellation()
        if let existing = flight,
           existing.generation != generation || existing.accessToken != credentials.accessToken ||
           existing.failedAt.map({ now().timeIntervalSince($0) >= 2 }) == true {
            // Do not interrupt an older successful renewal merely because a
            // newer access token now needs its own renewal.
            flight = nil
        }
        if flight == nil {
            flight = Flight(generation: generation, accessToken: credentials.accessToken,
                            task: Task { try await operation() })
        }
        guard let active = flight else { throw CancellationError() }
        let result: StoredCredentials
        do {
            result = try await active.task.value
        } catch {
            if flight?.id == active.id, flight?.failedAt == nil { flight?.failedAt = now() }
            throw error
        }
        try Task.checkCancellation()
        guard flight?.id == active.id else { throw CancellationError() }
        return result
    }
}
