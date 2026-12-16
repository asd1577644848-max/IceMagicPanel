import AppKit
import SwiftUI

class MetricHoverTrackingView: NSView {
    var onChange: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        addTrackingArea(NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        onChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onChange?(false)
    }
}

struct MetricHoverTrackingViewRepresentable: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> MetricHoverTrackingView {
        let view = MetricHoverTrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: MetricHoverTrackingView, context: Context) {
        nsView.onChange = onChange
    }
}

// Share tracking behavior, but keep the account tooltip click-through so
// double-click and context-menu actions reach the underlying controls.
final class TooltipTrackingView: MetricHoverTrackingView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

}

struct TooltipTrackingViewRepresentable: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> TooltipTrackingView {
        let view = TooltipTrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: TooltipTrackingView, context: Context) {
        nsView.onChange = onChange
    }
}

struct PanelView: View {
    @ObservedObject var state: PanelState

    var body: some View {
        Group {
            if !state.isAuthenticated {
                LoginView(state: state)
                    .environment(\.colorScheme, .light)
            } else if state.showingDetails {
                DetailsView(state: state)
                    .environment(\.colorScheme, .dark)
            } else {
                SummaryView(state: state)
                    .environment(\.colorScheme, .dark)
            }
        }
        .frame(width: !state.isAuthenticated ? 300 : (state.showingDetails ? 380 : 250), height: !state.isAuthenticated ? 250 : (state.showingDetails ? 550 : 168), alignment: .top)
        // The window resize supplies the transition. Animating the inner
        // conditional view at the same time can leave a stale dark strip on
        // a transparent borderless panel during the resize.
        .transition(.identity)
        .background {
            if !state.isAuthenticated {
                Color.white.opacity(0.58)
            } else {
                ZStack {
                    Rectangle().fill(Color.black.opacity(0.38))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(state.showingDetails ? 0.16 : 0.26), lineWidth: 0.8)
        }
        .overlay(alignment: .top) {
            PanelDragStrip()
                .frame(maxWidth: .infinity)
                .frame(height: 10)
                .padding(.horizontal, 14)
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .opacity(state.contentOpacity)
        .onChange(of: state.isPinned) { pinned in
            state.applyWindowLevel()
        }
        .onChange(of: state.isAuthenticated) { authenticated in
            let targetSize = NSSize(width: authenticated ? 250 : 300, height: authenticated ? 168 : 250)
            if let panelWindow = state.panelWindow {
                let topY = panelWindow.frame.maxY
                panelWindow.setContentSize(targetSize)
                panelWindow.setFrameOrigin(NSPoint(x: panelWindow.frame.origin.x, y: topY - targetSize.height))
            }
        }
    }
}

struct LoginView: View {
    @ObservedObject var state: PanelState
    @State private var email: String
    @State private var password = ""

    init(state: PanelState) {
        self.state = state
        _email = State(initialValue: UserDefaults.standard.string(forKey: "icemagic.rememberedEmail") ?? "")
    }

    private func submit() {
        guard !state.isLoading, !email.isEmpty, !password.isEmpty else { return }
        state.login(email: email.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: "snowflake")
                    .foregroundStyle(.cyan)
                Text("icemagic")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelDragRegion())

            Text("登录后查看账户数据")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            Text("登录状态会安全保存在 macOS 钥匙串，不保存密码")
                .font(.system(size: 10, weight: .regular))
                .foregroundStyle(.secondary)

            TextField("邮箱", text: $email)
                .textFieldStyle(.roundedBorder)
                .textContentType(.username)
                .disabled(state.isLoading)
            SecureField("密码", text: $password)
                .textFieldStyle(.roundedBorder)
                .textContentType(.password)
                .disabled(state.isLoading)
                .onSubmit(submit)

            if let errorMessage = state.errorMessage {
                Text(errorMessage)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }

            HStack {
                Spacer()
                Button(state.isLoading ? "登录中..." : "登录", action: submit)
                .disabled(state.isLoading || email.isEmpty || password.isEmpty)
            }
        }
        .padding(20)
    }
}

struct SummaryView: View {
    @ObservedObject var state: PanelState
    @State private var isHoveringEstimate = false

    // Keep the header and data area on the same centered column inside the
    // 250pt widget. This prevents intrinsic child widths from creating a
    // visually heavier left or right margin.
    private let contentWidth: CGFloat = 218

    private var averageDailyCost: Double? {
        let completedDays = Array(state.costs.dropLast()).filter { $0 > 0 }
        guard !completedDays.isEmpty else { return nil }
        return completedDays.reduce(0, +) / Double(completedDays.count)
    }

    private var estimatedDays: Double? {
        guard let averageDailyCost, averageDailyCost > 0 else { return nil }
        return max(state.balance / averageDailyCost, 0)
    }

    private var balanceRatio: Double {
        guard let estimatedDays else { return 0 }
        return min(max(estimatedDays / 7, 0), 1)
    }

    private var balanceColor: Color {
        guard let estimatedDays else { return .secondary }
        if estimatedDays >= 7 { return .green }
        if estimatedDays >= 3 { return .yellow }
        return .red
    }

    private var estimatedUsageText: String {
        guard let estimatedDays else { return "预计还能使用：暂无数据" }
        if estimatedDays < 1 { return "预计还能使用不足 1 天" }
        if estimatedDays >= 10 { return String(format: "预计还能使用约 %.0f 天", estimatedDays) }
        return String(format: "预计还能使用约 %.1f 天", estimatedDays)
    }

    private var recentHourText: String {
        guard let recentHourCost = state.recentHourCost else {
            return "当前小时消费暂无数据"
        }
        return "当前小时消费 \(formatCurrency(recentHourCost))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HeaderView(state: state)

            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .lastTextBaseline, spacing: 4) {
                    Text(formatCurrency(state.balance))
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.62)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 118, alignment: .leading)
                    Spacer(minLength: 2)
                }
                // Do not include the speed caption in the balance baseline
                // calculation: it would increase row height and compress the
                // main amount in the fixed-height widget.
                .overlay(alignment: .trailing) {
                    OutputSpeedView(snapshot: state.outputSpeed, error: state.outputSpeedError, keyName: state.outputSpeedKeyName)
                }

                BalanceProgressView(value: balanceRatio, color: balanceColor)

                HStack(spacing: 8) {
                    HoverMetricView(
                        title: "今日消费",
                        value: formatCurrency(state.todayCost),
                        alternateTitle: "累计消费",
                        alternateValue: state.cumulativeCost.map(formatCurrency) ?? "暂无数据",
                        tint: .orange
                    )
                    HoverMetricView(
                        title: "今日 Token",
                        value: formatTokens(state.todayTokens * 1_000_000),
                        alternateTitle: "累计 Token",
                        alternateValue: state.cumulativeTokens.map { formatTokens($0 * 1_000_000) } ?? "暂无数据",
                        tint: .blue
                    )
                }

                HStack {
                    ZStack(alignment: .leading) {
                        Text(isHoveringEstimate ? recentHourText : estimatedUsageText)
                            .id(isHoveringEstimate ? "recent-hour-cost" : "estimated-days")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                            .transition(.asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .top).combined(with: .opacity)
                            ))
                    }
                    .frame(width: 150, alignment: .leading)
                    .clipped()
                    .contentShape(Rectangle())
                    .overlay {
                        MetricHoverTrackingViewRepresentable { hovering in
                            guard hovering != isHoveringEstimate else { return }
                            withAnimation(.easeInOut(duration: 1.0)) {
                                isHoveringEstimate = hovering
                            }
                        }
                    }
                    Spacer()
                    Text("更新于 \(state.updatedAt, style: .time)")
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }

            }
            .frame(width: contentWidth, alignment: .leading)
            .padding(.bottom, 4)
            .opacity(state.refreshFlash ? 0.35 : 1)
            .animation(.easeInOut(duration: 0.5), value: state.refreshFlash)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

struct BalanceProgressView: View {
    let value: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.18))
                Capsule()
                    .fill(color)
                    .frame(width: value > 0 ? max(8, proxy.size.width * value) : 0)
            }
        }
        .frame(height: 8)
        .animation(.easeOut(duration: 0.25), value: value)
    }
}

struct HeaderView: View {
    @ObservedObject var state: PanelState
    @State private var showingRefreshOptions = false
    @State private var showingAccountHint = false

    private let contentWidth: CGFloat = 218

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "snowflake")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.cyan)
                .frame(width: 21, height: 23)
                .background(Color.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))

            Text("icemagic")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    state.switchAccount()
                }
                .help("双击切换账号")
                .onContinuousHover { phase in
                    let hovering: Bool
                    switch phase {
                    case .active:
                        hovering = true
                    case .ended:
                        hovering = false
                    }
                    guard showingAccountHint != hovering else { return }
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showingAccountHint = hovering
                    }
                }
                .background {
                    TooltipTrackingViewRepresentable { hovering in
                        guard showingAccountHint != hovering else { return }
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showingAccountHint = hovering
                        }
                    }
                }
                .popover(isPresented: $showingAccountHint, arrowEdge: .bottom) {
                    Text("双击切换账号\n点击菜单栏雪花图标可隐藏或退出")
                        .font(.system(size: 11, weight: .medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .environment(\.colorScheme, .dark)
                }

            HStack(spacing: 4) {
                Circle()
                    .fill(state.connectionStatus.color)
                    .frame(width: 7, height: 7)
                Text(state.connectionStatus.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(width: 44, alignment: .leading)
            .help(state.compatibilityNotice ?? state.connectionStatus.title)
            Spacer()

            Button {
                showingRefreshOptions.toggle()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(state.isLoading ? 360 : 0))
                    .animation(
                        state.isLoading
                            ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                            : .default,
                        value: state.isLoading
                    )
            }
            .buttonStyle(.plain)
            .frame(width: 18, height: 22)
            .help(state.isLoading ? "刷新中" : "刷新数据和设置频率：每 \(state.refreshIntervalMinutes) 分钟")
            .popover(isPresented: $showingRefreshOptions, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        state.refresh(manual: true)
                        showingRefreshOptions = false
                    } label: {
                        Label("立即刷新", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    ForEach([1, 5, 15, 30, 60], id: \.self) { minutes in
                        Button {
                            state.setRefreshInterval(minutes)
                            showingRefreshOptions = false
                        } label: {
                            HStack {
                                Text("每 \(minutes) 分钟")
                                Spacer()
                                if state.refreshIntervalMinutes == minutes {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(8)
                .frame(width: 128)
                .background(Color.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .environment(\.colorScheme, .dark)
            }

            Button {
                state.togglePositionLock()
            } label: {
                Image(systemName: state.isPositionLocked ? "lock.fill" : "lock.open")
            }
            .buttonStyle(.plain)
            .frame(width: 18, height: 22)
            .help(state.isPositionLocked ? "解锁位置" : "锁定位置")

            Button {
                state.togglePinned()
            } label: {
                Image(systemName: state.isPinned ? "pin.fill" : "pin")
            }
            .buttonStyle(.plain)
            .frame(width: 18, height: 22)
            .help(state.isPinned ? "取消置顶" : "始终置顶")

            Button {
                state.switchToDetails(true)
            } label: {
                Image(systemName: "chart.xyaxis.line")
            }
            .buttonStyle(.plain)
            .frame(width: 18, height: 22)
            .help("查看详情")
        }
        .foregroundStyle(.primary)
        .frame(width: contentWidth, alignment: .leading)
        .padding(.top, 7)
        .padding(.bottom, 4)
        .background(PanelDragRegion())
    }
}

struct HoverMetricView: View {
    let title: String
    let value: String
    let alternateTitle: String
    let alternateValue: String
    let tint: Color
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .leading) {
                Text(isHovering ? alternateTitle : title)
                    .id(isHovering ? "alternate-title" : "today-title")
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .top).combined(with: .opacity)
                    ))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .frame(height: 12, alignment: .leading)
            .clipped()
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)

            ZStack(alignment: .leading) {
                Text(isHovering ? alternateValue : value)
                    .id(isHovering ? "alternate-value" : "today-value")
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .top).combined(with: .opacity)
                    ))
                    .lineLimit(1)
                    .minimumScaleFactor(0.52)
            }
            .frame(height: 18, alignment: .leading)
            .clipped()
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
        .contentShape(RoundedRectangle(cornerRadius: 11))
        .overlay {
            MetricHoverTrackingViewRepresentable { hovering in
                guard hovering != isHovering else { return }
                withAnimation(.easeInOut(duration: 1.0)) {
                    isHovering = hovering
                }
            }
        }
    }
}
