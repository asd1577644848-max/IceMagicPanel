import Foundation

// Server totals remain authoritative for the selected API key, while local
// task/project/model ranks remain estimates. The difference is never spread
// across local rows because the platform does not expose that attribution.
struct BillingReconciler {
    func reconcile(report: TaskUsageReport, calibration: BillingCalibration) -> BillingReconciliation {
        let estimated = report.estimatedCost
        return BillingReconciliation(
            localEstimatedCost: estimated,
            serverActualCost: calibration.actualCost,
            serverActualTokens: calibration.actualTokens,
            unallocatedCost: calibration.actualCost - (estimated ?? 0),
            updatedAt: calibration.updatedAt,
            keyName: calibration.keyName,
            serverOnlyTokens: calibration.actualTokens.map { max(0, $0 - report.totalTokens) }
        )
    }
}
