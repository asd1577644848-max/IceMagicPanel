import SwiftUI

struct DetailsView: View {
    @ObservedObject var state: PanelState
    @State private var showsAllModels = false

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 14) {
            HStack {
                Button {
                    state.switchToDetails(false)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                Text("使用趋势")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                Spacer()
                Text("近 7 日")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .background(PanelDragRegion())

            SmoothTrendCard(title: "消费趋势", unit: "¥", values: state.costs, labels: state.labels, tint: Color(red: 0.15, green: 0.86, blue: 0.76))
            SmoothTrendCard(title: "Token 使用量", unit: "M", values: state.tokens, labels: state.labels, tint: Color(red: 0.30, green: 0.62, blue: 1.0))

            DetailRangePicker(selectedRange: state.detailRange) { range in
                showsAllModels = false
                state.setDetailRange(range)
            }

            DetailConsumptionCard(
                range: state.detailRange,
                costs: state.detailCosts,
                labels: state.detailLabels,
                isLoading: state.isDetailLoading,
                errorMessage: state.detailError
            )

            ModelConsumptionCard(
                range: state.detailRange,
                models: state.detailModels,
                isLoading: state.isDetailLoading,
                errorMessage: state.detailError,
                showsAll: $showsAllModels
            )

            }
            .padding(20)
        }
        .background(Color(red: 0.045, green: 0.05, blue: 0.065))
    }
}

struct DetailRangePicker: View {
    let selectedRange: DetailUsageRange
    let selectRange: (DetailUsageRange) -> Void

    var body: some View {
        HStack(spacing: 5) {
            Text("消费明细")
                .font(.system(size: 14, weight: .semibold))
            Spacer(minLength: 8)
            ForEach(DetailUsageRange.allCases) { range in
                Button {
                    selectRange(range)
                } label: {
                    Text(range.pickerTitle)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(range == selectedRange ? .black : .secondary)
                        .frame(minWidth: 31, minHeight: 23)
                        .padding(.horizontal, 2)
                        .background(
                            range == selectedRange ? Color.white.opacity(0.9) : Color.white.opacity(0.075),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("显示\(range.detailTitle)消费明细")
            }
        }
    }
}

struct DetailConsumptionCard: View {
    let range: DetailUsageRange
    let costs: [Double]
    let labels: [String]
    let isLoading: Bool
    let errorMessage: String?
    @State private var hoveredIndex: Int?

    private var periodTotal: Double {
        costs.reduce(0, +)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(range.detailTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(range.axisTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.8))
                }
                Spacer()
                if isLoading && !costs.isEmpty {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在更新")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                } else if let index = hoveredIndex, labels.indices.contains(index), costs.indices.contains(index) {
                    Text("\(labels[index])  \(formatCurrency(costs[index]))")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(red: 0.22, green: 0.85, blue: 0.72))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                } else if !costs.isEmpty {
                    Text("\(range.detailTitle)累计  \(formatCurrency(periodTotal))")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(red: 0.22, green: 0.85, blue: 0.72))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                }
            }

            Group {
                if isLoading && costs.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.red.opacity(0.9))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if costs.isEmpty {
                    Text("该时间范围暂无消费记录")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DetailBarChart(values: costs, labels: labels, hoveredIndex: $hoveredIndex)
                        .opacity(isLoading ? 0.42 : 1)
                }
            }
            .frame(height: 146)
        }
        .padding(12)
        .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct DetailBarChart: View {
    let values: [Double]
    let labels: [String]
    @Binding var hoveredIndex: Int?

    private var labelIndexes: Set<Int> {
        guard !labels.isEmpty else { return [] }
        let desiredCount = min(5, labels.count)
        guard desiredCount > 1 else { return [0] }
        return Set((0..<desiredCount).map { position in
            Int((Double(position) * Double(labels.count - 1) / Double(desiredCount - 1)).rounded())
        })
    }

    var body: some View {
        GeometryReader { proxy in
            let axisWidth: CGFloat = 42
            let chartWidth = max(proxy.size.width - axisWidth, 1)
            let chartHeight: CGFloat = 110
            let maxValue = max(values.max() ?? 0, 0.01)
            let columnWidth = max(min(chartWidth / CGFloat(max(values.count, 1)) * 0.62, 12), 3)

            ZStack(alignment: .topLeading) {
                HStack(alignment: .top, spacing: 7) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(formatCurrency(maxValue))
                        Spacer()
                        Text(formatCurrency(maxValue / 2))
                        Spacer()
                        Text("¥0")
                    }
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: axisWidth - 7, height: chartHeight)

                    ZStack(alignment: .topLeading) {
                        Canvas { context, size in
                            for fraction in [0.0, 0.5, 1.0] {
                                let y = size.height * fraction
                                var grid = Path()
                                grid.move(to: CGPoint(x: 0, y: y))
                                grid.addLine(to: CGPoint(x: size.width, y: y))
                                context.stroke(grid, with: .color(.white.opacity(0.08)), style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                            }
                        }

                        HStack(alignment: .bottom, spacing: 0) {
                            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    RoundedRectangle(cornerRadius: 2.5)
                                        .fill(
                                            LinearGradient(
                                                colors: [Color(red: 0.18, green: 0.92, blue: 0.79), Color(red: 0.10, green: 0.48, blue: 0.62)],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                        )
                                        .frame(width: columnWidth, height: max(value / maxValue * (chartHeight - 3), value > 0 ? 3 : 1))
                                        .opacity(hoveredIndex == nil || hoveredIndex == index ? 1 : 0.42)
                                }
                                .frame(width: chartWidth / CGFloat(max(values.count, 1)), height: chartHeight)
                            }
                        }

                        Color.clear
                            .contentShape(Rectangle())
                            .onContinuousHover(coordinateSpace: .local) { phase in
                                switch phase {
                                case .active(let location):
                                    let index = Int((location.x / chartWidth * CGFloat(values.count)).rounded(.down))
                                    hoveredIndex = min(max(index, 0), values.count - 1)
                                case .ended:
                                    hoveredIndex = nil
                                }
                            }
                    }
                    .frame(width: chartWidth, height: chartHeight)
                }

                ForEach(labelIndexes.sorted(), id: \.self) { index in
                    Text(labels[index])
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .position(
                            x: axisWidth + chartWidth * (CGFloat(index) + 0.5) / CGFloat(max(labels.count, 1)),
                            y: chartHeight + 11
                        )
                }
            }
        }
    }
}

struct ModelConsumptionCard: View {
    let range: DetailUsageRange
    let models: [DashboardModel]
    let isLoading: Bool
    let errorMessage: String?
    @Binding var showsAll: Bool

    private var visibleModels: [DashboardModel] {
        showsAll ? models : Array(models.prefix(3))
    }

    private var totalCost: Double {
        models.reduce(0) { $0 + ($1.actualCost ?? 0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("模型消费")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(isLoading && !models.isEmpty ? "正在更新" : range.detailTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            if isLoading && models.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 62)
            } else if errorMessage != nil && models.isEmpty {
                Text("模型消费暂时无法加载")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 62)
            } else if models.isEmpty {
                Text("该时间范围暂无模型消费记录")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 62)
            } else {
                ForEach(visibleModels) { item in
                    ModelConsumptionRow(item: item, totalCost: totalCost)
                }
                .opacity(isLoading ? 0.42 : 1)
            }

            if models.count > 3 {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showsAll.toggle()
                    }
                } label: {
                    Text(showsAll ? "收起模型" : "查看全部模型（\(models.count)）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 0.30, green: 0.73, blue: 1.0))
                        .frame(maxWidth: .infinity, minHeight: 25)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ModelConsumptionRow: View {
    let item: DashboardModel
    let totalCost: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(item.model ?? "未命名模型")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text(formatCurrency(item.actualCost ?? 0))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(red: 0.20, green: 0.86, blue: 0.73))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }

            let share = totalCost > 0 ? (item.actualCost ?? 0) / totalCost : 0
            HStack(spacing: 0) {
                Text("\(formatRequestCount(item.requests ?? 0)) 请求")
                Text("  ·  \(formatTokens(item.totalTokens ?? 0)) Token")
                Spacer()
                Text(String(format: "%.1f%%", share * 100))
            }
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.68)

            GeometryReader { proxy in
                Capsule()
                    .fill(Color.white.opacity(0.11))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [Color(red: 0.24, green: 0.84, blue: 1.0), Color(red: 0.16, green: 0.88, blue: 0.71)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(proxy.size.width * min(max(share, 0), 1), share > 0 ? 2 : 0))
                    }
            }
            .frame(height: 4)
        }
        .padding(.vertical, 3)
    }
}

private func formatRequestCount(_ value: Int) -> String {
    value >= 10_000 ? String(format: "%.1f万", Double(value) / 10_000) : String(value)
}

func formatTokens(_ value: Double) -> String {
    if value >= 1_000_000_000 { return String(format: "%.2fB", value / 1_000_000_000) }
    if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
    if value >= 1_000 { return String(format: "%.1fK", value / 1_000) }
    return String(format: "%.0f", value)
}

func formatCurrency(_ value: Double) -> String {
    let absoluteValue = abs(value)
    if absoluteValue >= 100_000_000 {
        return String(format: "¥%.2f亿", value / 100_000_000)
    }
    if absoluteValue >= 10_000 {
        return String(format: "¥%.2f万", value / 10_000)
    }
    return String(format: "¥%.2f", value)
}

private func formatTrendTokens(_ valueInMillions: Double, suffix: Bool = false) -> String {
    if valueInMillions >= 1_000 {
        return String(format: "%.2fB%@", valueInMillions / 1_000, suffix ? " Token" : "")
    }
    return String(format: "%.0fM%@", valueInMillions, suffix ? " Token" : "")
}

struct SmoothTrendCard: View {
    let title: String
    let unit: String
    let values: [Double]
    let labels: [String]
    let tint: Color
    @State private var hoveredIndex: Int?
    @State private var animatedValues: [Double] = []

    private var plottedValues: [Double] {
        animatedValues.count == values.count && !animatedValues.isEmpty ? animatedValues : values
    }

    private var displayIndex: Int {
        hoveredIndex ?? max(plottedValues.count - 1, 0)
    }

    private var chartColors: [Color] {
        unit == "¥"
            ? [Color.cyan, Color.green]
            : [Color(red: 0.30, green: 0.78, blue: 1.0), Color(red: 0.22, green: 0.48, blue: 1.0)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if plottedValues.indices.contains(displayIndex) {
                    Text("\(labels[displayIndex])  \(formatPoint(plottedValues[displayIndex]))")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(chartColors[1])
                } else {
                    Text("暂无数据")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(formatAxis(values.max() ?? 0))
                        .fixedSize(horizontal: true, vertical: false)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                    Spacer()
                    Text(formatAxis((values.max() ?? 0) / 2))
                        .fixedSize(horizontal: true, vertical: false)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                    Spacer()
                    Text("0")
                        .fixedSize(horizontal: true, vertical: false)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
            }
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 122)

                GeometryReader { proxy in
                    let chartPoints = makeChartPoints(in: proxy.size)

                    ZStack(alignment: .topLeading) {
                        Canvas { context, size in
                            let points = makeChartPoints(in: size)
                            guard let first = points.first else { return }

                            var area = smoothPath(points: points)
                            area.addLine(to: CGPoint(x: points.last?.x ?? size.width, y: size.height))
                            area.addLine(to: CGPoint(x: first.x, y: size.height))
                            area.closeSubpath()

                            context.fill(
                                area,
                                with: .linearGradient(
                                    Gradient(colors: [chartColors[0].opacity(0.24), chartColors[1].opacity(0.035)]),
                                    startPoint: CGPoint(x: 0, y: 0),
                                    endPoint: CGPoint(x: 0, y: size.height)
                                )
                            )

                            context.clip(to: area)
                            for x in stride(from: 0.0, through: size.width, by: 7.0) {
                                for y in stride(from: 0.0, through: size.height, by: 7.0) {
                                    let dot = Path(ellipseIn: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6))
                                    context.fill(
                                        dot,
                                        with: .linearGradient(
                                            Gradient(colors: [chartColors[0].opacity(0.52), chartColors[1].opacity(0.52)]),
                                            startPoint: .zero,
                                            endPoint: CGPoint(x: size.width, y: 0)
                                        )
                                    )
                                }
                            }

                            context.stroke(
                                smoothPath(points: points),
                                with: .linearGradient(
                                    Gradient(colors: [chartColors[0].opacity(0.28), chartColors[1].opacity(0.28)]),
                                    startPoint: .zero,
                                    endPoint: CGPoint(x: size.width, y: 0)
                                ),
                                style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round)
                            )
                            context.stroke(
                                smoothPath(points: points),
                                with: .linearGradient(
                                    Gradient(colors: chartColors),
                                    startPoint: .zero,
                                    endPoint: CGPoint(x: size.width, y: 0)
                                ),
                                style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
                            )

                            for y in stride(from: 0.0, through: size.height, by: size.height / 2) {
                                var grid = Path()
                                grid.move(to: CGPoint(x: 0, y: y))
                                grid.addLine(to: CGPoint(x: size.width, y: y))
                                context.stroke(grid, with: .color(.white.opacity(0.08)), style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                            }
                        }

                        ForEach(Array(chartPoints.enumerated()), id: \.offset) { index, point in
                            Circle()
                                .fill(.clear)
                                .frame(width: 28, height: 28)
                                .overlay {
                                    ZStack {
                        if hoveredIndex == index || (hoveredIndex == nil && index == plottedValues.count - 1) {
                            Circle()
                                                .stroke(chartColors[1], lineWidth: 4)
                                                .frame(width: 17, height: 17)
                                        }
                                        Circle()
                                            .fill(chartColors[1])
                                            .frame(width: hoveredIndex == index ? 9 : 3, height: hoveredIndex == index ? 9 : 3)
                                            .overlay {
                                                if hoveredIndex == index {
                                                    Circle().stroke(.white.opacity(0.9), lineWidth: 2)
                                                }
                                            }
                                    }
                                }
                                .contentShape(Circle())
                                .position(point)
                        }

                        Color.clear
                            .contentShape(Rectangle())
                            .onContinuousHover(coordinateSpace: .local) { phase in
                                switch phase {
                                case .active(let location):
                                    guard proxy.size.width > 0, plottedValues.count > 1 else { return }
                                    let step = proxy.size.width / CGFloat(plottedValues.count - 1)
                                    let index = Int((location.x / step).rounded())
                                    hoveredIndex = min(max(index, 0), plottedValues.count - 1)
                                case .ended:
                                    hoveredIndex = nil
                                }
                            }
                    }
                }
                .frame(height: 122)
            }

            GeometryReader { proxy in
                let inset: CGFloat = 14
                let usableWidth = max(proxy.size.width - inset * 2, 1)
                let step = labels.count > 1 ? usableWidth / CGFloat(labels.count - 1) : usableWidth
                ZStack(alignment: .topLeading) {
                    ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                        Text(label)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .position(x: inset + CGFloat(index) * step, y: 7)
                    }
                }
            }
            .frame(height: 14)
            .padding(.leading, 34)

            HStack(spacing: 0) {
                Spacer().frame(width: 34)
                Text("日期")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)

            HStack {
                Text("近 7 日累计")
                Spacer()
                Text(formatTotal())
                    .foregroundStyle(tint)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
        .onAppear {
            animatedValues = values
        }
        .onChange(of: values) { newValues in
            guard newValues.count == animatedValues.count else {
                animatedValues = newValues
                return
            }
            withAnimation(.easeInOut(duration: 0.7)) {
                animatedValues = newValues
            }
        }
    }

    private func makeChartPoints(in size: CGSize) -> [CGPoint] {
        let maxValue = max(plottedValues.max() ?? 1, 1)
        let horizontalInset: CGFloat = 14
        let verticalInset: CGFloat = 12
        let chartWidth = max(size.width - horizontalInset * 2, 1)
        let chartHeight = max(size.height - verticalInset * 2, 1)
        let step = plottedValues.count > 1 ? chartWidth / CGFloat(plottedValues.count - 1) : chartWidth
        return plottedValues.enumerated().map { index, value in
            CGPoint(
                x: horizontalInset + CGFloat(index) * step,
                y: size.height - verticalInset - CGFloat(value / maxValue) * chartHeight
            )
        }
    }

    private func formatAxis(_ value: Double) -> String {
        unit == "¥" ? formatCurrency(value) : formatTrendTokens(value)
    }

    private func formatPoint(_ value: Double) -> String {
        unit == "¥" ? formatCurrency(value) : formatTrendTokens(value, suffix: true)
    }

    private func formatTotal() -> String {
        unit == "¥"
            ? formatCurrency(values.reduce(0, +))
            : formatTrendTokens(values.reduce(0, +), suffix: true)
    }
}

private func smoothPath(points: [CGPoint]) -> Path {
    var path = Path()
    guard let first = points.first else { return path }
    path.move(to: first)

    guard points.count > 1 else { return path }
    for index in 1..<points.count {
        let p0 = index > 1 ? points[index - 2] : points[index - 1]
        let p1 = points[index - 1]
        let p2 = points[index]
        let p3 = index + 1 < points.count ? points[index + 1] : p2
        let control1 = CGPoint(
            x: p1.x + (p2.x - p0.x) / 6,
            y: p1.y + (p2.y - p0.y) / 6
        )
        let control2 = CGPoint(
            x: p2.x - (p3.x - p1.x) / 6,
            y: p2.y - (p3.y - p1.y) / 6
        )
        path.addCurve(to: p2, control1: control1, control2: control2)
    }
    return path
}
