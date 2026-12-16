import SwiftUI

private enum BillingRankDimension: String, CaseIterable, Identifiable {
    case task
    case model

    var id: String { rawValue }
    var title: String {
        switch self {
        case .task: return "任务"
        case .model: return "模型"
        }
    }
}

struct TaskUsageView: View {
    @ObservedObject var controller: TaskUsageController
    @State private var dimension: BillingRankDimension = .task
    @State private var isCustomDatePickerPresented = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    rangePicker
                    summary
                    status
                    ranking
                }
                .frame(maxWidth: 552, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(18)
            }
        }
        .frame(minWidth: 580, idealWidth: 600, minHeight: 560, idealHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "chart.bar.doc.horizontal")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Codex 任务费用")
                    .font(.system(size: 16, weight: .semibold))
                Text("仅扫描本机 Codex 会话记录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.refreshLocalUsage()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("刷新本地会话记录")
            .disabled(controller.isLoading)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var rangePicker: some View {
        HStack(alignment: .center, spacing: 6) {
            Picker("统计周期", selection: $controller.selectedRange) {
                ForEach(TaskUsageRange.allCases) { range in
                    Text(range.title).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 380, alignment: .leading)

            Button {
                isCustomDatePickerPresented = true
            } label: {
                Label(controller.isShowingCustomRange ? controller.customRangeLabel : "日期", systemImage: "calendar")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .frame(height: 24, alignment: .center)
            .help("选择自定义统计日期")
            .popover(isPresented: $isCustomDatePickerPresented, arrowEdge: .bottom) {
                customDatePicker
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var customDatePicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择要查看的日期")
                .font(.system(size: 14, weight: .semibold))
            DatePicker("选择日期", selection: $controller.customStartDate, in: ...Date(), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.graphical)
                .scaleEffect(1.4, anchor: .topLeading)
                .frame(width: 205, height: 215, alignment: .topLeading)
            Button("查看当天") {
                controller.applyCustomDay()
                isCustomDatePickerPresented = false
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(14)
        .frame(width: 235)
    }

    private var summary: some View {
        HStack(spacing: 8) {
            metric("本地 Token", value: TaskUsageFormat.tokens(controller.report?.totalTokens ?? 0), accent: .primary)
            metric(controller.usesHistoricalRateReference ? "本地参考" : "本地估算", value: TaskUsageFormat.currency(controller.report?.estimatedCost), accent: .blue)
            metric("服务器实际", value: TaskUsageFormat.currency(controller.calibration?.actualCost), accent: .green)
            metric("待归属", value: controller.reconciliation.map { TaskUsageFormat.currency($0.unallocatedCost) } ?? "未校准", accent: .orange)
        }
    }

    private func metric(_ label: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(9)
        .frame(width: 126, height: 62, alignment: .leading)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    @ViewBuilder
    private var status: some View {
        if let errorMessage = controller.errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
        } else if controller.isLoading {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("正在读取本机会话记录")
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        } else if let reconciliation = controller.reconciliation {
            Text(calibrationStatusText(reconciliation, calibration: controller.calibration, report: controller.report))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.82)
        } else if let report = controller.report, report.unpricedTokens > 0 {
            Text("已有本地 Token，等待获取模型价格与服务器账单校准")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        } else if let scan = controller.lastScan {
            Text("已扫描 \(scan.filesScanned) 个会话文件 · 最后本地更新 \(timeText(controller.report?.localUpdatedAt ?? Date()))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private func calibrationStatusText(_ reconciliation: BillingReconciliation, calibration: BillingCalibration?, report: TaskUsageReport?) -> String {
        var items = ["已校准", timeText(reconciliation.updatedAt)]
        if let rateEvidence = calibration?.rateEvidence {
            switch rateEvidence.verification {
            case .currentVerified:
                if let multiplier = rateEvidence.multiplier { items.append("当前倍率 \(TaskUsageFormat.multiplier(multiplier)) 已确认") }
            case .historicalVerified:
                if let multiplier = rateEvidence.multiplier {
                    items.append("历史倍率 \(TaskUsageFormat.multiplier(multiplier)) 已取证，本地任务金额仅供参考")
                }
            case .historicalUnverified:
                items.append("历史倍率待确认，服务器实际为最终金额")
            case .unavailable:
                items.append("倍率暂不可确认")
            }
        }
        if let serverOnlyTokens = reconciliation.serverOnlyTokens, serverOnlyTokens > 0 {
            items.append("服务器独有 \(TaskUsageFormat.tokens(serverOnlyTokens))")
        }
        guard let evidence = report?.pricingEvidence else { return items.joined(separator: " · ") }
        if evidence.boundaryPendingTokens > 0 {
            items.append("\(TaskUsageFormat.tokens(evidence.boundaryPendingTokens)) 倍率待确认")
        } else if evidence.unpricedTokens > 0 {
            items.append("\(TaskUsageFormat.tokens(evidence.unpricedTokens)) 暂不估算")
        } else if evidence.legacyCurrentRateTokens > 0 {
            items.append("升级前 \(TaskUsageFormat.tokens(evidence.legacyCurrentRateTokens)) 按旧估算")
        }
        return items.joined(separator: " · ")
    }

    private var ranking: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("费用排行")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Picker("排行维度", selection: $dimension) {
                    ForEach(BillingRankDimension.allCases) { dimension in
                        Text(dimension.title).tag(dimension)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 175)
            }
            let rows = rows(for: dimension)
            if let reference = rows.compactMap(\.currentPriceReference).first {
                Text("参考≈金额：按 \(reference.observedAt.formatted(.dateTime.month().day().hour().minute())) 价格快照 · \(TaskUsageFormat.multiplier(reference.multiplier))；非历史实际，不计入上方汇总及差额。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if dimension == .model, !controller.modelComparisons.isEmpty {
                serverModelComparison
            }
            if rows.isEmpty {
                VStack(spacing: 9) {
                    Image(systemName: "tray")
                        .font(.system(size: 23))
                        .foregroundStyle(.secondary)
                    Text("此周期暂无本地任务记录")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                    .frame(maxWidth: .infinity, minHeight: 210)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        rankingRow(row, index: index + 1)
                        if index < rows.count - 1 { Divider() }
                    }
                }
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    private var serverModelComparison: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("服务器模型核对")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(controller.modelComparisons.enumerated()), id: \.element.id) { entry in
                serverModelComparisonRow(entry.element)
            }
            ForEach(controller.unmatchedServerModels) { row in
                serverUnmatchedModelRow(row)
            }
            Text("仅比较同名模型的汇总；未匹配模型不会被强行归属到任务。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(9)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func serverModelComparisonRow(_ row: ServerModelComparison) -> some View {
        let local = TaskUsageFormat.currency(row.localEstimatedCost)
        let actual = TaskUsageFormat.currency(row.serverActualCost)
        let difference = row.costDifference.map(TaskUsageFormat.currency)
        return HStack(spacing: 8) {
            Text(row.model)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text("本地 \(local)")
            Text("实际 \(actual)")
            if let difference {
                Text("差 \(difference)")
                    .foregroundStyle(row.costDifference == 0 ? Color.secondary : Color.orange)
            }
        }
        .font(.system(size: 11, design: .rounded))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private func serverUnmatchedModelRow(_ row: ServerModelUsage) -> some View {
        HStack(spacing: 8) {
            Text(row.model)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text("仅服务器")
                .foregroundStyle(.secondary)
            Text(TaskUsageFormat.currency(row.actualCost))
            if let tokens = row.totalTokens {
                Text(TaskUsageFormat.tokens(tokens))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 11, design: .rounded))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private func rankingRow(_ row: BillingRankRow, index: Int) -> some View {
        HStack(spacing: 12) {
            Text("\(index)")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(row.detail) · \(TaskUsageFormat.tokens(row.tokens)) Token")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            Text(row.amountLabel)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(row.currentPriceReference != nil ? Color.orange : (row.estimatedCost == nil ? Color.secondary : Color.primary))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .help(referenceHelp(row))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func rows(for dimension: BillingRankDimension) -> [BillingRankRow] {
        guard let report = controller.report else { return [] }
        switch dimension {
        case .task: return report.taskRows
        case .model: return report.modelRows
        }
    }

    private func referenceHelp(_ row: BillingRankRow) -> String {
        guard let reference = row.currentPriceReference else {
            return row.unpricedTokens > 0 ? "缺少历史计费证据或可用价格，未补写账本。" : "已保存的本地估算金额"
        }
        return "将本行可识别模型的全部 Token 按最近保存的价格和倍率重新试算，并非历史实际费用。\n覆盖 \(TaskUsageFormat.tokens(reference.coveredTokens)) / \(TaskUsageFormat.tokens(reference.totalTokens)) Token\n倍率：\(TaskUsageFormat.multiplier(reference.multiplier))\n价格观察时间：\(reference.observedAt.formatted(date: .numeric, time: .standard))\n版本：\(reference.version)\n账本原估算：\(TaskUsageFormat.currency(row.estimatedCost))；不覆盖账本、不参与服务器差额。"
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

@MainActor
final class TaskUsageWindowController: NSWindowController {
    private enum PlacementKey {
        static let originX = "icemagic.taskUsage.origin.x"
        static let topY = "icemagic.taskUsage.top.y"
    }

    private let usageController: TaskUsageController
    private var moveObserver: NSObjectProtocol?

    init(state: PanelState) {
        usageController = TaskUsageController { selection in
            try await state.loadCodexBillingRemote(selection: selection)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Codex 任务费用"
        window.minSize = NSSize(width: 580, height: 560)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TaskUsageView(controller: usageController))
        super.init(window: window)
        restoreWindowOrigin(window)
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: window,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }
            UserDefaults.standard.set(window.frame.origin.x, forKey: PlacementKey.originX)
            UserDefaults.standard.set(window.frame.maxY, forKey: PlacementKey.topY)
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let moveObserver {
            NotificationCenter.default.removeObserver(moveObserver)
        }
    }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        usageController.refreshLocalUsage()
    }

    private func restoreWindowOrigin(_ window: NSWindow) {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: PlacementKey.originX) != nil,
              defaults.object(forKey: PlacementKey.topY) != nil else {
            window.center()
            return
        }

        let savedOrigin = NSPoint(
            x: defaults.double(forKey: PlacementKey.originX),
            y: defaults.double(forKey: PlacementKey.topY) - window.frame.height
        )
        let visibleFrame = NSScreen.screens.first(where: { $0.frame.contains(savedOrigin) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
        guard let visibleFrame else {
            window.center()
            return
        }

        let maxX = max(visibleFrame.minX, visibleFrame.maxX - window.frame.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - window.frame.height)
        window.setFrameOrigin(NSPoint(
            x: min(max(savedOrigin.x, visibleFrame.minX), maxX),
            y: min(max(savedOrigin.y, visibleFrame.minY), maxY)
        ))
    }
}
