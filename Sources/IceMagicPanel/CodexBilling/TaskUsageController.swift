import Foundation
import Combine

struct LocalBillingUpdate {
    let summary: LocalUsageStore.ScanSummary
    let report: TaskUsageReport
    let calibration: BillingCalibration?
}

enum TaskUsageServiceError: LocalizedError {
    case storageUnavailable

    var errorDescription: String? {
        switch self {
        case .storageUnavailable: return "本地账本暂时无法打开"
        }
    }
}

// SQLite and file scanning stay off the main actor, so opening task usage does
// not interfere with the compact floating panel or its refresh interactions.
actor LocalBillingService {
    private let store: LocalUsageStore?

    init(databaseURL: URL = LocalUsageStore.defaultDatabaseURL()) {
        store = try? LocalUsageStore(databaseURL: databaseURL)
    }

    func refresh(range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws -> LocalBillingUpdate {
        guard let store else { throw TaskUsageServiceError.storageUnavailable }
        let summary = try store.scanSessions()
        let report = try store.report(for: range, now: now, calendar: calendar)
        let calibration = try store.calibration(for: range, now: now, calendar: calendar)
        return LocalBillingUpdate(summary: summary, report: report, calibration: calibration)
    }

    func apply(remote: RemoteBillingSnapshot, range: TaskUsageRange, now: Date = Date(), calendar: Calendar = .current) throws -> LocalBillingUpdate {
        guard let store else { throw TaskUsageServiceError.storageUnavailable }
        try store.savePricingRules(remote.pricing.rules)
        _ = try store.priceUnpricedLedger(with: remote.pricing.rules)
        try store.saveCalibration(remote.calibration, for: range, now: now, calendar: calendar)
        return LocalBillingUpdate(
            summary: LocalUsageStore.ScanSummary(filesScanned: 0, newEvents: 0, malformedLines: 0, truncatedFiles: 0),
            report: try store.report(for: range, now: now, calendar: calendar),
            calibration: try store.calibration(for: range, now: now, calendar: calendar)
        )
    }
}

@MainActor
final class TaskUsageController: ObservableObject {
    @Published var selectedRange: TaskUsageRange = .today {
        didSet { refreshLocalUsage() }
    }
    @Published private(set) var report: TaskUsageReport?
    @Published private(set) var calibration: BillingCalibration?
    @Published private(set) var lastScan: LocalUsageStore.ScanSummary?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let service: LocalBillingService
    private let remoteLoader: ((TaskUsageRange) async throws -> RemoteBillingSnapshot)?
    private var refreshGeneration = 0

    init(
        service: LocalBillingService = LocalBillingService(),
        remoteLoader: ((TaskUsageRange) async throws -> RemoteBillingSnapshot)? = nil
    ) {
        self.service = service
        self.remoteLoader = remoteLoader
    }

    var reconciliation: BillingReconciliation? {
        guard let report, let calibration else { return nil }
        return BillingReconciler().reconcile(report: report, calibration: calibration)
    }

    func refreshLocalUsage() {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let range = selectedRange
        isLoading = true
        errorMessage = nil
        Task { [weak self, service] in
            do {
                let update = try await service.refresh(range: range)
                guard let self, generation == self.refreshGeneration, range == self.selectedRange else { return }
                self.report = update.report
                self.calibration = update.calibration
                self.lastScan = update.summary
                if let remoteLoader = self.remoteLoader {
                    await self.refreshRemoteUsage(using: remoteLoader, range: range, generation: generation)
                }
                guard generation == self.refreshGeneration else { return }
                self.isLoading = false
            } catch {
                guard let self, generation == self.refreshGeneration else { return }
                self.isLoading = false
                self.errorMessage = "本地记录扫描失败"
                DebugLog.write("codex billing local scan failed: \(String(describing: type(of: error)))")
            }
        }
    }

    private func refreshRemoteUsage(
        using loader: @escaping (TaskUsageRange) async throws -> RemoteBillingSnapshot,
        range: TaskUsageRange,
        generation: Int
    ) async {
        do {
            let remote = try await loader(range)
            let update = try await service.apply(remote: remote, range: range)
            guard generation == refreshGeneration, range == selectedRange else { return }
            report = update.report
            calibration = update.calibration
        } catch {
            guard generation == refreshGeneration else { return }
            // Local accounting is still useful when the authenticated API is
            // unavailable or changes shape. Do not hide it behind a remote error.
            DebugLog.write("codex billing remote sync deferred: \(String(describing: type(of: error)))")
        }
    }
}
