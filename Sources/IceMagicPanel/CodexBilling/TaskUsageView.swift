import SwiftUI

private enum BillingRankDimension: String, CaseIterable, Identifiable {
    case task
    case project
    case model

    var id: String { rawValue }
    var title: String {
        switch self {
        case .task: return "任务"
        case .project: return "项目"
        case .model: return "模型"
        }
    }
}

struct TaskUsageView: View {
    @ObservedObject var controller: TaskUsageController
    @State private var dimension: BillingRankDimension = .task

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    rangePicker
                    summary
                    status
                    ranking
                }
                .padding(18)
            }
        }
        .frame(minWidth: 620, idealWidth: 680, minHeight: 560, idealHeight: 620)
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
        Picker("统计周期", selection: $controller.selectedRange) {
            ForEach(TaskUsageRange.allCases) { range in
                Text(range.title).tag(range)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private var summary: some View {
        HStack(spacing: 10) {
            metric("本地 Token", value: TaskUsageFormat.tokens(controller.report?.totalTokens ?? 0), accent: .primary)
            metric("本地估算", value: TaskUsageFormat.currency(controller.report?.estimatedCost), accent: .blue)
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
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        .padding(12)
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
            Text("已校准 · \(reconciliation.keyName) · 最后更新 \(timeText(reconciliation.updatedAt))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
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
                .frame(width: 190)
            }
            let rows = rows(for: dimension)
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
            Text(TaskUsageFormat.currency(row.estimatedCost))
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(row.estimatedCost == nil ? .secondary : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func rows(for dimension: BillingRankDimension) -> [BillingRankRow] {
        guard let report = controller.report else { return [] }
        switch dimension {
        case .task: return report.taskRows
        case .project: return report.projectRows
        case .model: return report.modelRows
        }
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
    private let usageController: TaskUsageController

    init(state: PanelState) {
        usageController = TaskUsageController { range in
            try await state.loadCodexBillingRemote(range: range)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Codex 任务费用"
        window.minSize = NSSize(width: 620, height: 560)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TaskUsageView(controller: usageController))
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        usageController.refreshLocalUsage()
    }
}
