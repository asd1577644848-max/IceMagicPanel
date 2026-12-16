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
protocol LocalBillingProviding: Sendable {
    func refresh(selection: TaskUsageSelection, now: Date, calendar: Calendar) async throws -> LocalBillingUpdate
    func apply(remote: RemoteBillingSnapshot, selection: TaskUsageSelection, now: Date, calendar: Calendar) async throws -> LocalBillingUpdate
}

actor LocalBillingService: LocalBillingProviding {
    private let store: LocalUsageStore?

    init(databaseURL: URL = LocalUsageStore.defaultDatabaseURL()) {
        store = try? LocalUsageStore(databaseURL: databaseURL)
    }

    func refresh(selection: TaskUsageSelection, now: Date = Date(), calendar: Calendar = .current) throws -> LocalBillingUpdate {
        try Task.checkCancellation()
        guard let store else { throw TaskUsageServiceError.storageUnavailable }
        let summary = try store.scanSessions()
        let report = try store.report(for: selection, now: now, calendar: calendar)
        let calibration = try store.calibration(for: selection, now: now, calendar: calendar)
        return LocalBillingUpdate(summary: summary, report: report, calibration: calibration)
    }

    func apply(remote: RemoteBillingSnapshot, selection: TaskUsageSelection, now: Date = Date(), calendar: Calendar = .current) throws -> LocalBillingUpdate {
        try Task.checkCancellation()
        guard let store else { throw TaskUsageServiceError.storageUnavailable }
        if remote.calibration.rateEvidence.verification == .currentVerified,
           let pricing = remote.pricing {
            let rateTransition = try store.savePricingObservation(remote.rateObservation)
            let transition = try store.savePricingRules(pricing.rules, rateTransition: rateTransition)
            _ = try store.correctPreReleasePerMillionPricing(with: pricing.rules)
            _ = try store.priceUnpricedLedger(with: pricing.rules, transition: transition, restrictedTo: selection.interval(now: now, calendar: calendar))
            _ = try store.repairSnapshotOnlyBoundaries()
        }
        try store.saveCalibration(remote.calibration, for: selection, now: now, calendar: calendar)
        return LocalBillingUpdate(
            summary: LocalUsageStore.ScanSummary(filesScanned: 0, newEvents: 0, malformedLines: 0, truncatedFiles: 0),
            report: try store.report(for: selection, now: now, calendar: calendar),
            calibration: try store.calibration(for: selection, now: now, calendar: calendar)
        )
    }
}

@MainActor
final class TaskUsageController: ObservableObject {
    @Published var selectedRange: TaskUsageRange = .today {
        didSet {
            activeSelection = .preset(selectedRange)
            refreshLocalUsage()
        }
    }
    @Published var customStartDate: Date
    @Published var customEndDate: Date
    @Published private(set) var report: TaskUsageReport?
    @Published private(set) var calibration: BillingCalibration?
    @Published private(set) var lastScan: LocalUsageStore.ScanSummary?
    @Published private(set) var serverModels = [ServerModelUsage]()
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let service: any LocalBillingProviding
    private let remoteLoader: ((TaskUsageSelection) async throws -> RemoteBillingSnapshot)?
    private var activeSelection: TaskUsageSelection = .preset(.today)
    private var refreshGeneration = 0
    private var refreshTask: Task<Void, Never>?
    private var displayedSelection: TaskUsageSelection?

    init(
        service: any LocalBillingProviding = LocalBillingService(),
        remoteLoader: ((TaskUsageSelection) async throws -> RemoteBillingSnapshot)? = nil
    ) {
        let defaultCustomDate = Calendar.current.date(byAdding: .day, value: -2, to: Date()) ?? Date()
        self.customStartDate = defaultCustomDate
        self.customEndDate = defaultCustomDate
        self.service = service
        self.remoteLoader = remoteLoader
    }

    deinit { refreshTask?.cancel() }

    var customRangeLabel: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        let start = formatter.string(from: customStartDate)
        let end = formatter.string(from: customEndDate)
        return start == end ? start : "\(start) 至 \(end)"
    }

    var isShowingCustomRange: Bool {
        if case .custom = activeSelection { return true }
        return false
    }

    func applyCustomDateRange() {
        if customEndDate < customStartDate { customEndDate = customStartDate }
        activeSelection = .custom(startDate: customStartDate, endDate: customEndDate)
        refreshLocalUsage()
    }

    func applyCustomDay() {
        customEndDate = customStartDate
        applyCustomDateRange()
    }

    var reconciliation: BillingReconciliation? {
        guard let report, let calibration else { return nil }
        return BillingReconciler().reconcile(report: report, calibration: calibration)
    }

    var usesHistoricalRateReference: Bool {
        calibration?.rateEvidence.verification.isHistorical ?? false
    }

    var modelComparisons: [ServerModelComparison] {
        let local = Dictionary(uniqueKeysWithValues: (report?.modelRows ?? []).map { ($0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), $0) })
        let remote = Dictionary(uniqueKeysWithValues: serverModels.map { ($0.id, $0) })
        let keys = Set(local.keys).union(remote.keys)
        return keys.compactMap { key in
            guard let localRow = local[key], let remoteRow = remote[key] else { return nil }
            return ServerModelComparison(model: localRow.title, localTokens: localRow.tokens, localEstimatedCost: localRow.estimatedCost, serverTokens: remoteRow.totalTokens, serverActualCost: remoteRow.actualCost)
        }.sorted {
            ($0.serverActualCost ?? $0.localEstimatedCost ?? 0) > ($1.serverActualCost ?? $1.localEstimatedCost ?? 0)
        }
    }

    var unmatchedServerModels: [ServerModelUsage] {
        let localIDs = Set((report?.modelRows ?? []).map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return serverModels
            .filter { !localIDs.contains($0.id) }
            .sorted { ($0.actualCost ?? 0) > ($1.actualCost ?? 0) }
    }

    func refreshLocalUsage() {
        refreshTask?.cancel()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let selection = activeSelection
        if displayedSelection != selection {
            report = nil
            calibration = nil
            lastScan = nil
        }
        // Models are not persisted by range. Never pair old remote models
        // with the newly selected local report, even when the API fails.
        serverModels = []
        isLoading = true
        errorMessage = nil
        refreshTask = Task { [weak self, service] in
            do {
                let update = try await service.refresh(selection: selection, now: Date(), calendar: .current)
                try Task.checkCancellation()
                guard let self, generation == self.refreshGeneration, selection == self.activeSelection else { return }
                self.report = update.report
                self.calibration = update.calibration
                self.lastScan = update.summary
                self.displayedSelection = selection
                if let remoteLoader = self.remoteLoader {
                    await self.refreshRemoteUsage(using: remoteLoader, selection: selection, generation: generation)
                }
                guard generation == self.refreshGeneration else { return }
                self.isLoading = false
            } catch {
                guard let self, generation == self.refreshGeneration else { return }
                self.isLoading = false
                if Task.isCancelled || error is CancellationError { return }
                self.errorMessage = "本地记录扫描失败"
                DebugLog.write("codex billing local scan failed: \(String(describing: type(of: error)))")
            }
        }
    }

    private func refreshRemoteUsage(
        using loader: @escaping (TaskUsageSelection) async throws -> RemoteBillingSnapshot,
        selection: TaskUsageSelection,
        generation: Int
    ) async {
        do {
            let remote = try await loader(selection)
            try Task.checkCancellation()
            guard generation == refreshGeneration, selection == activeSelection else { return }
            let update = try await service.apply(remote: remote, selection: selection, now: Date(), calendar: .current)
            try Task.checkCancellation()
            guard generation == refreshGeneration, selection == activeSelection else { return }
            report = update.report
            calibration = update.calibration
            serverModels = remote.serverModels
        } catch {
            guard generation == refreshGeneration else { return }
            if Task.isCancelled || error is CancellationError { return }
            // Local accounting is still useful when the authenticated API is
            // unavailable or changes shape. Do not hide it behind a remote error.
            DebugLog.write("codex billing remote sync deferred: \(String(describing: type(of: error)))")
        }
    }
}
