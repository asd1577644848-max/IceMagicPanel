import SwiftUI

struct OutputSpeedView: View {
    let snapshot: OutputSpeedSnapshot?
    let error: String?
    var keyName = "Mac Mini Codex"
    @State private var hovering = false

    var body: some View {
        // Updates the age of the displayed sample locally, with no network work.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let now = context.date
            let latest = snapshot?.latest(now: now)
            let stale = latest.map { now.timeIntervalSince($0.date) > 300 } ?? true
            let presentation = OutputSpeedPresentation(snapshot: snapshot, error: error, hovering: hovering, now: now)
            let value = presentation.value
            let transport = presentation.transport
            let caption = presentation.caption
            VStack(alignment: .trailing, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    if let transport {
                        Text(transport)
                            .font(.system(size: 7, weight: .medium))
                            .foregroundStyle(transport == "WS" ? Color(.sRGB, red: 228 / 255, green: 223 / 255, blue: 254 / 255, opacity: 1) : Color.blue.opacity(0.95))
                            .padding(.horizontal, 3)
                            .padding(.vertical, 2)
                            // Sampled from the supplied website badge: #6033A6 / #E4DFFE.
                            .background(transport == "WS" ? Color(.sRGB, red: 96 / 255, green: 51 / 255, blue: 166 / 255, opacity: 1) : Color.blue.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                            .fixedSize()
                    }
                    Text(value.map { String(format: "%.1f", $0) } ?? "—")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text("tok/s")
                        .font(.system(size: 8, weight: .medium))
                        .fixedSize()
                        .foregroundStyle(.secondary)
                }
                Text(caption)
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: 88, height: 34, alignment: .trailing)
            .opacity(error != nil || stale ? 0.55 : 1)
            .animation(.easeInOut(duration: 0.5), value: value)
            .contentShape(Rectangle())
            .overlay {
                MetricHoverTrackingViewRepresentable { hovering = $0 }
            }
            .help(helpText(now: now))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(caption)，\(value.map { String(format: "%.1f", $0) } ?? "暂无数据") Token 每秒")
        }
    }

    private func helpText(now: Date) -> String {
        var lines = ["仅 \(keyName) · 已完成请求", "菜单栏 → 测速 API Key 可切换；不影响任务费用统计", "输出 Token ÷ 总耗时（含首字等待），随面板刷新", "悬停：刷新前5分钟加权平均；并发请求耗时分别累计"]
        if let error { lines.append(error) }
        if let snapshot {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            lines.append("\(error == nil ? "检查于" : "上次成功检查") \(formatter.string(from: snapshot.checkedAt)) · 刷新前5分钟 \(snapshot.recentSamples(now: min(now, snapshot.checkedAt)).count) 笔有效样本")
            if let latest = snapshot.latest(now: now) {
                lines.append("\(error == nil ? "最近" : "历史记录")：\(latest.model) · \(latest.transport.rawValue) · \(formatter.string(from: latest.date))（请求记录时间）")
            }
            if !snapshot.windowComplete { lines.append("记录未覆盖完整区间，暂不显示平均值") }
        }
        return lines.joined(separator: "\n")
    }
}
