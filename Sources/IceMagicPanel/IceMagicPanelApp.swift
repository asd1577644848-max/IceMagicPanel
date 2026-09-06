import AppKit
import SwiftUI
import Security
import ServiceManagement
import Combine

enum DebugLog {
    private static let queue = DispatchQueue(label: "cn.icemagic.panel.diagnostics", qos: .utility)
    private static let maximumBytes = 512 * 1024
    private static let retainedArchives = 3

    static func write(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        queue.async {
            let manager = FileManager.default
            guard let directory = Self.diagnosticDirectory(using: manager) else { return }
            let fileURL = directory.appendingPathComponent("icemagic-panel.log")
            Self.rotateIfNeeded(fileURL, incomingBytes: data.count, using: manager)

            if manager.fileExists(atPath: fileURL.path),
                let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    static func errorCategory(_ error: Error) -> String {
        if let apiError = error as? APIError { return apiError.diagnosticCategory }
        if let urlError = error as? URLError { return "url.\(urlError.code.rawValue)" }
        return "unknown"
    }

    private static func diagnosticDirectory(using manager: FileManager) -> URL? {
        guard let applicationSupport = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = applicationSupport
            .appendingPathComponent("cn.icemagic.panel", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            return directory
        } catch {
            return nil
        }
    }

    private static func rotateIfNeeded(_ fileURL: URL, incomingBytes: Int, using manager: FileManager) {
        guard let attributes = try? manager.attributesOfItem(atPath: fileURL.path),
              let size = attributes[.size] as? NSNumber,
              size.intValue + incomingBytes > maximumBytes else { return }

        let archiveURL = { (index: Int) in fileURL.appendingPathExtension("\(index)") }
        try? manager.removeItem(at: archiveURL(retainedArchives))
        if retainedArchives > 1 {
            for index in stride(from: retainedArchives - 1, through: 1, by: -1) {
                let source = archiveURL(index)
                let destination = archiveURL(index + 1)
                if manager.fileExists(atPath: source.path) {
                    try? manager.moveItem(at: source, to: destination)
                }
            }
        }
        try? manager.moveItem(at: fileURL, to: archiveURL(1))
    }
}

enum ConnectionStatus {
    case connecting
    case online
    case offline
    case compatibility

    var title: String {
        switch self {
        case .connecting: return "连接中"
        case .online: return "在线"
        case .offline: return "离线"
        case .compatibility: return "需更新"
        }
    }

    var color: Color {
        switch self {
        case .connecting: return .orange
        case .online: return .green
        case .offline: return .red
        case .compatibility: return .orange
        }
    }
}

enum DetailUsageRange: String, CaseIterable, Identifiable {
    case last24Hours
    case yesterday
    case days7
    case days30
    case year

    var id: String { rawValue }

    var pickerTitle: String {
        switch self {
        case .last24Hours: return "24h"
        case .yesterday: return "昨日"
        case .days7: return "7日"
        case .days30: return "30日"
        case .year: return "1年"
        }
    }

    var detailTitle: String {
        switch self {
        case .last24Hours: return "近 24 小时"
        case .yesterday: return "昨日"
        case .days7: return "近 7 日"
        case .days30: return "近 30 日"
        case .year: return "近 1 年"
        }
    }

    var granularity: String {
        switch self {
        case .last24Hours, .yesterday: return "hour"
        case .days7, .days30, .year: return "day"
        }
    }

    var axisTitle: String {
        switch self {
        case .last24Hours, .yesterday: return "时间"
        case .days7, .days30: return "日期"
        case .year: return "月份"
        }
    }

    func requestRange(now: Date = Date(), calendar: Calendar = .current) -> UsageDateRange {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let today = calendar.startOfDay(for: now)
        let start: Date
        let end: Date
        switch self {
        case .last24Hours:
            // The dashboard API accepts date boundaries rather than timestamps.
            start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
            end = today
        case .yesterday:
            end = calendar.date(byAdding: .day, value: -1, to: today) ?? today
            start = calendar.date(byAdding: .day, value: -1, to: end) ?? end
        case .days7:
            start = calendar.date(byAdding: .day, value: -6, to: today) ?? today
            end = today
        case .days30:
            start = calendar.date(byAdding: .day, value: -29, to: today) ?? today
            end = today
        case .year:
            start = calendar.date(byAdding: .month, value: -11, to: today) ?? today
            end = today
        }
        return UsageDateRange(
            startDate: formatter.string(from: start),
            endDate: formatter.string(from: end),
            granularity: granularity
        )
    }
}

struct UsageDateRange {
    let startDate: String
    let endDate: String
    let granularity: String
}

@main
struct IceMagicPanelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var panel: NSPanel?
    private var statusItem: NSStatusItem?
    private var showHideItem: NSMenuItem?
    private var positionLockItem: NSMenuItem?
    private var launchAtLoginItem: NSMenuItem?
    private var taskUsageWindowController: TaskUsageWindowController?
    private var stateObservation: AnyCancellable?
    private let state = PanelState()
    private var moveObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let rootView = PanelView(state: state)
            .background(WindowAccessor(state: state))
        let hostingView = NSHostingView(rootView: rootView)

        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 250),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.title = "icemagic"
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hostingView
        restorePanelOrigin(panel)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.panel = panel
        setupStatusItem()
        stateObservation = state.$balance
            .combineLatest(state.$isAuthenticated)
            .receive(on: RunLoop.main)
            .sink { [weak self] balance, isAuthenticated in
                self?.updateStatusItem(balance: balance, isAuthenticated: isAuthenticated)
            }
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }
            UserDefaults.standard.set(window.frame.origin.x, forKey: "icemagic.panel.origin.x")
            UserDefaults.standard.set(window.frame.maxY, forKey: "icemagic.panel.top.y")
        }
    }

    deinit {
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
    }

    private func restorePanelOrigin(_ panel: NSWindow) {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "icemagic.panel.origin.x") != nil else {
            panel.center()
            return
        }
        let x = defaults.double(forKey: "icemagic.panel.origin.x")
        let topY: Double
        if defaults.object(forKey: "icemagic.panel.top.y") != nil {
            topY = defaults.double(forKey: "icemagic.panel.top.y")
        } else {
            // Migrate the original bottom-left coordinate once.
            topY = defaults.double(forKey: "icemagic.panel.origin.y") + panel.frame.height
        }
        let origin = NSPoint(x: x, y: topY - panel.frame.height)
        let visibleFrame = NSScreen.screens.first(where: { $0.frame.contains(origin) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
        guard let visibleFrame else { panel.center(); return }
        let clampedX = min(max(origin.x, visibleFrame.minX), visibleFrame.maxX - panel.frame.width)
        let clampedY = min(max(origin.y, visibleFrame.minY), visibleFrame.maxY - panel.frame.height)
        panel.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = makeStatusIcon()
        item.button?.imagePosition = .imageLeading
        item.button?.imageScaling = .scaleNone
        item.button?.title = ""

        let menu = NSMenu()
        menu.delegate = self

        let showHide = NSMenuItem(title: "隐藏小组件", action: #selector(togglePanel), keyEquivalent: "")
        showHide.target = self
        menu.addItem(showHide)
        showHideItem = showHide

        let refresh = NSMenuItem(title: "立即刷新", action: #selector(refreshData), keyEquivalent: "")
        refresh.target = self
        menu.addItem(refresh)

        let taskUsage = NSMenuItem(title: "Codex 任务费用", action: #selector(showTaskUsage), keyEquivalent: "")
        taskUsage.target = self
        menu.addItem(taskUsage)

        let positionLock = NSMenuItem(title: "锁定位置", action: #selector(togglePositionLock), keyEquivalent: "")
        positionLock.target = self
        menu.addItem(positionLock)
        positionLockItem = positionLock
        menu.addItem(.separator())

        let switchAccount = NSMenuItem(title: "切换账号", action: #selector(switchAccount), keyEquivalent: "")
        switchAccount.target = self
        menu.addItem(switchAccount)

        let launchAtLogin = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLogin.target = self
        menu.addItem(launchAtLogin)
        launchAtLoginItem = launchAtLogin

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 icemagic", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
        updateStatusItem(balance: state.balance, isAuthenticated: state.isAuthenticated)
        updateLaunchAtLoginState()
    }

    private func makeStatusIcon() -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: "snowflake", accessibilityDescription: "icemagic") else {
            return nil
        }

        let icon = NSImage(size: NSSize(width: 18, height: 18))
        icon.lockFocus()
        symbol.isTemplate = true
        symbol.draw(
            in: NSRect(x: 1, y: 2, width: 16, height: 16),
            from: .zero,
            operation: .sourceOver,
            fraction: 1
        )
        icon.unlockFocus()
        icon.isTemplate = true
        return icon
    }

    private func updateStatusItem(balance: Double, isAuthenticated: Bool) {
        guard let button = statusItem?.button else { return }
        button.title = isAuthenticated ? " \(formatCurrency(balance))" : ""
        button.toolTip = isAuthenticated ? "icemagic，可用余额" : "icemagic"
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateLaunchAtLoginState()
        showHideItem?.title = panel?.isVisible == true ? "隐藏小组件" : "显示小组件"
        positionLockItem?.title = state.isPositionLocked ? "解锁位置" : "锁定位置"
    }

    @objc private func togglePanel() {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
            showHideItem?.title = "显示小组件"
        } else {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            showHideItem?.title = "隐藏小组件"
        }
    }

    @objc private func refreshData() {
        state.refresh(manual: true)
    }

    @objc private func showTaskUsage() {
        if taskUsageWindowController == nil {
            taskUsageWindowController = TaskUsageWindowController(state: state)
        }
        taskUsageWindowController?.show()
    }

    @objc private func togglePositionLock() {
        state.togglePositionLock()
    }

    @objc private func switchAccount() {
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        state.switchAccount()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            DebugLog.write("launch at login change failed: \(DebugLog.errorCategory(error))")
        }
        updateLaunchAtLoginState()
    }

    private func updateLaunchAtLoginState() {
        launchAtLoginItem?.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// macOS 27 no longer consistently honors isMovableByWindowBackground for a
// borderless panel hosted by SwiftUI. Keep an explicit AppKit drag region
// behind each header so controls still receive their own clicks.
struct PanelDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> PanelDragRegionView {
        PanelDragRegionView()
    }

    func updateNSView(_ nsView: PanelDragRegionView, context: Context) {}
}

class PanelDragRegionView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // SwiftUI background views can otherwise be skipped by AppKit hit testing
    // on macOS 27. Foreground controls still win hit testing before this view.
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard window?.isMovableByWindowBackground == true else { return }
        window?.performDrag(with: event)
    }
}

// A fixed top strip makes the drag affordance reliable even when SwiftUI
// labels and buttons occupy most of a compact header.
struct PanelDragStrip: NSViewRepresentable {
    func makeNSView(context: Context) -> PanelDragStripView {
        PanelDragStripView()
    }

    func updateNSView(_ nsView: PanelDragStripView, context: Context) {}
}

final class PanelDragStripView: PanelDragRegionView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        toolTip = "从顶部横条拖动小组件"
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let indicator = NSRect(
            x: (bounds.width - 24) / 2,
            y: (bounds.height - 2) / 2,
            width: 24,
            height: 2
        )
        NSColor.white.withAlphaComponent(0.38).setFill()
        NSBezierPath(roundedRect: indicator, xRadius: 1, yRadius: 1).fill()
    }
}

@MainActor
final class PanelState: ObservableObject {
    @Published var balance = 0.0
    @Published var todayCost = 0.0
    @Published var todayTokens = 0.0
    @Published var recentHourCost: Double?
    @Published var cumulativeCost: Double?
    @Published var cumulativeTokens: Double?
    @Published var todayRequests = 0
    @Published var costs: [Double] = []
    @Published var tokens: [Double] = []
    @Published var labels: [String] = []
    @Published var updatedAt = Date()
    @Published var isPinned = true
    @Published var isPositionLocked = false
    @Published var showingDetails = false
    @Published var contentOpacity = 1.0
    @Published var refreshIntervalMinutes: Int
    @Published var isAuthenticated = false
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var connectionStatus: ConnectionStatus = .connecting
    @Published var compatibilityNotice: String?
    @Published var refreshFlash = false
    @Published var detailRange: DetailUsageRange = .last24Hours
    @Published var detailCosts: [Double] = []
    @Published var detailLabels: [String] = []
    @Published var detailModels: [DashboardModel] = []
    @Published var isDetailLoading = false
    @Published var detailError: String?
    weak var panelWindow: NSWindow?
    private var refreshTimer: Timer?
    private let api = IceMagicAPIClient()
    private let credentialStore = SerializedKeychainStore(store: KeychainStore())
    private var cachedCredentials: StoredCredentials?
    private var flashTask: Task<Void, Never>?
    private var sessionRestoreTask: Task<Void, Never>?
    private var dashboardRequestID = 0
    private var detailRequestID = 0
    private var sessionGeneration = SessionGeneration()

    init() {
        let defaults = UserDefaults.standard
        let savedInterval = defaults.integer(forKey: "icemagic.refreshIntervalMinutes")
        refreshIntervalMinutes = [1, 5, 15, 30, 60].contains(savedInterval) ? savedInterval : 5
        if defaults.object(forKey: "icemagic.isPinned") != nil {
            isPinned = defaults.bool(forKey: "icemagic.isPinned")
        }
        if defaults.object(forKey: "icemagic.isPositionLocked") != nil {
            isPositionLocked = defaults.bool(forKey: "icemagic.isPositionLocked")
        }
        scheduleRefresh()
        let generation = sessionGeneration.value
        sessionRestoreTask = Task { [weak self] in
            await self?.restoreSession(generation: generation)
        }
    }

    deinit {
        refreshTimer?.invalidate()
        flashTask?.cancel()
        sessionRestoreTask?.cancel()
    }

    func refresh(manual: Bool = false) {
        let requestID = nextDashboardRequestID()
        let generation = sessionGeneration.value
        Task { await loadDashboard(flashCycles: manual ? 3 : 1, requestID: requestID, generation: generation) }
    }

    // The task billing window is allowed to use the already-authenticated
    // session, but it never receives Keychain access or persists token data.
    func loadCodexBillingRemote(range: TaskUsageRange) async throws -> RemoteBillingSnapshot {
        let generation = sessionGeneration.value
        let credentials: StoredCredentials?
        if let cachedCredentials {
            credentials = cachedCredentials
        } else {
            credentials = await loadCredentials()
        }
        guard isCurrentSession(generation), let credentials else { throw APIError.unauthorized }
        do {
            return try await RemoteBillingService(api: api).load(accessToken: credentials.accessToken, range: range)
        } catch let error as APIError where error == .unauthorized {
            let refreshed = try await api.refresh(using: credentials.refreshToken)
            guard isCurrentSession(generation), await saveCredentials(refreshed, generation: generation) else {
                throw APIError.unauthorized
            }
            cachedCredentials = refreshed
            return try await RemoteBillingService(api: api).load(accessToken: refreshed.accessToken, range: range)
        }
    }

    func setRefreshInterval(_ minutes: Int) {
        refreshIntervalMinutes = minutes
        UserDefaults.standard.set(minutes, forKey: "icemagic.refreshIntervalMinutes")
        scheduleRefresh()
        refresh(manual: true)
    }

    func togglePinned() {
        isPinned.toggle()
        UserDefaults.standard.set(isPinned, forKey: "icemagic.isPinned")
        applyWindowLevel()
    }

    func togglePositionLock() {
        isPositionLocked.toggle()
        UserDefaults.standard.set(isPositionLocked, forKey: "icemagic.isPositionLocked")
        applyWindowLevel()
    }

    func switchToDetails(_ details: Bool) {
        guard details != showingDetails, contentOpacity > 0.9 else { return }
        withAnimation(.easeOut(duration: 0.12)) {
            contentOpacity = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) { [weak self] in
            guard let self else { return }
            showingDetails = details
            resizePanel(forDetails: details)
            if details {
                refreshDetailUsage()
            }
            DispatchQueue.main.async {
                withAnimation(.easeIn(duration: 0.18)) {
                    self.contentOpacity = 1
                }
            }
        }
    }

    private func resizePanel(forDetails details: Bool) {
        guard let panelWindow else { return }
        let topY = panelWindow.frame.maxY
        let size = NSSize(
            width: details ? 380 : 250,
            height: details ? 550 : 168
        )
        panelWindow.setContentSize(size)
        panelWindow.setFrameOrigin(NSPoint(x: panelWindow.frame.origin.x, y: topY - size.height))
    }

    func applyWindowLevel() {
        panelWindow?.level = isPinned ? .floating : .normal
        panelWindow?.isMovableByWindowBackground = !isPositionLocked
    }

    private func scheduleRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(refreshIntervalMinutes * 60),
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func login(email: String, password: String) {
        sessionRestoreTask?.cancel()
        sessionRestoreTask = nil
        let generation = beginNewSession()
        Task { await performLogin(email: email, password: password, generation: generation) }
    }

    func logout() {
        sessionRestoreTask?.cancel()
        sessionRestoreTask = nil
        _ = beginNewSession()
        clearCredentialsInBackground()
        cachedCredentials = nil
        isAuthenticated = false
        isLoading = false
        errorMessage = nil
        balance = 0
        todayCost = 0
        todayTokens = 0
        recentHourCost = nil
        costs = []
        tokens = []
        labels = []
        detailCosts = []
        detailLabels = []
        detailModels = []
        detailError = nil
        isDetailLoading = false
    }

    func switchAccount() {
        Task {
            await fadeContent(to: 0)
            logout()
            await fadeContent(to: 1)
        }
    }

    private func restoreSession(generation: Int) async {
        guard isCurrentSession(generation), !Task.isCancelled,
              let credentials = await loadCredentials(),
              isCurrentSession(generation), !Task.isCancelled else { return }
        do {
            let refreshed = try await api.refresh(using: credentials.refreshToken)
            guard isCurrentSession(generation), !Task.isCancelled else { return }
            guard await saveCredentials(refreshed, generation: generation) else { return }
            guard isCurrentSession(generation), !Task.isCancelled else { return }
            cachedCredentials = refreshed
            isAuthenticated = true
            await loadDashboard(requestID: nextDashboardRequestID(), generation: generation)
        } catch {
            guard isCurrentSession(generation), !Task.isCancelled else { return }
            if (error as? APIError)?.isCompatibilityIssue == true {
                compatibilityNotice = "平台接口可能已更新"
                connectionStatus = .compatibility
            } else {
                connectionStatus = .offline
            }
            if (error as? APIError) == .unauthorized {
                await clearCredentials(generation: generation)
                cachedCredentials = nil
                isAuthenticated = false
                errorMessage = "登录状态已失效，请重新登录"
            } else {
                errorMessage = "登录续期失败，请稍后重试"
            }
        }
    }

    private func performLogin(email: String, password: String, generation: Int) async {
        isLoading = true
        errorMessage = nil
        DebugLog.write("login started")
        do {
            let credentials = try await api.login(email: email, password: password)
            guard isCurrentSession(generation) else { return }
            guard await saveCredentials(credentials, generation: generation) else { return }
            guard isCurrentSession(generation) else { return }
            cachedCredentials = credentials
            UserDefaults.standard.set(email, forKey: "icemagic.rememberedEmail")
            await presentAuthenticatedPanel(generation: generation)
        } catch {
            guard isCurrentSession(generation) else { return }
            DebugLog.write("login failed: \(DebugLog.errorCategory(error))")
            connectionStatus = .offline
            errorMessage = userFacingMessage(for: error, fallback: "登录失败，请稍后重试")
        }
        if isCurrentSession(generation) { isLoading = false }
    }

    private func nextDashboardRequestID() -> Int {
        dashboardRequestID &+= 1
        return dashboardRequestID
    }

    private func beginNewSession() -> Int {
        dashboardRequestID &+= 1
        detailRequestID &+= 1
        return sessionGeneration.advance()
    }

    private func isCurrentSession(_ generation: Int) -> Bool {
        sessionGeneration.isCurrent(generation)
    }

    private func loadDashboard(
        flashCycles: Int = 1,
        requestID: Int,
        generation: Int,
        allowsSessionRenewal: Bool = true
    ) async {
        guard isCurrentSession(generation) else { return }
        let availableCredentials: StoredCredentials?
        if let cachedCredentials {
            availableCredentials = cachedCredentials
        } else {
            availableCredentials = await loadCredentials()
        }
        guard isCurrentSession(generation), let credentials = availableCredentials else {
            isAuthenticated = false
            isLoading = false
            return
        }
        cachedCredentials = credentials
        isLoading = true
        if connectionStatus != .online {
            connectionStatus = .connecting
        }
        DebugLog.write("dashboard load started")
        do {
            async let statsTask = api.dashboardStats(accessToken: credentials.accessToken)
            async let trendTask = api.dashboardTrend(accessToken: credentials.accessToken)
            async let meTask = api.me(accessToken: credentials.accessToken)
            let (stats, trend, user) = try await (statsTask, trendTask, meTask)
            guard isCurrentSession(generation), requestID == dashboardRequestID else {
                DebugLog.write("dashboard response ignored as stale request")
                return
            }
            balance = user.balance ?? stats.balance ?? 0
            todayCost = stats.todayActualCost ?? 0
            todayTokens = (stats.todayTokens ?? 0) / 1_000_000
            recentHourCost = nil
            cumulativeCost = stats.totalActualCost
            cumulativeTokens = stats.totalTokens.map { $0 / 1_000_000 }
            todayRequests = stats.todayRequests ?? 0
            let trendByDate = Dictionary(trend.map { ($0.date, $0) }, uniquingKeysWith: { _, latest in latest })
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: Date())
            let dates = (0..<7).compactMap { offset in
                calendar.date(byAdding: .day, value: offset - 6, to: today)
            }
            let dateKeys = dates.map { formatter.string(from: $0) }
            costs = dateKeys.map { trendByDate[$0]?.actualCost ?? 0 }
            tokens = dateKeys.map { (trendByDate[$0]?.totalTokens ?? 0) / 1_000_000 }
            labels = dateKeys.map(Self.displayDate)
            updatedAt = Date()
            errorMessage = nil
            compatibilityNotice = nil
            connectionStatus = .online
            triggerRefreshFlash(cycles: flashCycles)
            if showingDetails {
                refreshDetailUsage()
            }

            // The hourly metric is supplemental. Do not make the main panel
            // wait for a slower or temporarily unavailable hourly response.
            let api = self.api
            let accessToken = credentials.accessToken
            Task { @MainActor [weak self] in
                do {
                    let hourlyTrend = try await api.dashboardHourlyTrend(accessToken: accessToken)
                    guard let self,
                          self.isCurrentSession(generation),
                          requestID == self.dashboardRequestID else { return }
                    self.recentHourCost = Self.currentHourCost(from: hourlyTrend)
                } catch {
                    guard let self,
                          self.isCurrentSession(generation),
                          requestID == self.dashboardRequestID else { return }
                    self.recentHourCost = nil
                    if (error as? APIError)?.isCompatibilityIssue == true {
                        self.compatibilityNotice = "平台接口可能已更新"
                        self.connectionStatus = .compatibility
                    }
                    DebugLog.write("hourly trend load failed: \(DebugLog.errorCategory(error))")
                }
            }
        } catch {
            guard isCurrentSession(generation), requestID == dashboardRequestID else {
                DebugLog.write("dashboard error ignored as stale request")
                return
            }
            DebugLog.write("dashboard load failed: \(DebugLog.errorCategory(error))")
            if (error as? APIError)?.isCompatibilityIssue == true {
                compatibilityNotice = "平台接口可能已更新"
                connectionStatus = .compatibility
                errorMessage = "平台接口可能已更新，请等待小组件兼容修复"
                isLoading = false
                return
            }
            connectionStatus = .offline
            if (error as? APIError) == .unauthorized, allowsSessionRenewal {
                await renewSessionAndRetryDashboard(
                    credentials: credentials,
                    flashCycles: flashCycles,
                    requestID: requestID,
                    generation: generation
                )
                return
            }
            if (error as? APIError) == .unauthorized {
                await clearCredentials(generation: generation)
                cachedCredentials = nil
                isAuthenticated = false
                errorMessage = "登录状态已失效，请重新登录"
            } else {
                errorMessage = userFacingMessage(for: error, fallback: "数据更新失败，请稍后重试")
            }
        }
        if isCurrentSession(generation) { isLoading = false }
    }

    func setDetailRange(_ range: DetailUsageRange) {
        guard range != detailRange else { return }
        detailRange = range
        refreshDetailUsage()
    }

    func refreshDetailUsage() {
        detailRequestID &+= 1
        let requestID = detailRequestID
        let range = detailRange
        let generation = sessionGeneration.value
        Task { await loadDetailUsage(range: range, requestID: requestID, generation: generation) }
    }

    private func loadDetailUsage(
        range: DetailUsageRange,
        requestID: Int,
        generation: Int,
        allowsSessionRenewal: Bool = true
    ) async {
        guard isCurrentSession(generation) else { return }
        let availableCredentials: StoredCredentials?
        if let cachedCredentials {
            availableCredentials = cachedCredentials
        } else {
            availableCredentials = await loadCredentials()
        }
        guard isCurrentSession(generation), let credentials = availableCredentials else { return }

        let query = range.requestRange()
        isDetailLoading = true
        detailError = nil
        do {
            async let trendTask = api.dashboardTrend(
                accessToken: credentials.accessToken,
                startDate: query.startDate,
                endDate: query.endDate,
                granularity: query.granularity
            )
            async let modelsTask = api.dashboardModels(
                accessToken: credentials.accessToken,
                startDate: query.startDate,
                endDate: query.endDate
            )
            let (trend, modelResponse) = try await (trendTask, modelsTask)
            guard isCurrentSession(generation), requestID == detailRequestID, range == detailRange else { return }
            let series = Self.detailSeries(from: trend, range: range)
            detailCosts = series.costs
            detailLabels = series.labels
            // “模型消费”只展示已产生可见人民币消费的模型，避免将
            // 平台零费用后台记录（例如 auto-review）当成用户模型消费。
            detailModels = (modelResponse.models ?? [])
                .filter { ($0.actualCost ?? 0) >= 0.005 }
                .sorted { ($0.actualCost ?? 0) > ($1.actualCost ?? 0) }
            isDetailLoading = false
        } catch {
            guard isCurrentSession(generation), requestID == detailRequestID else { return }
            if (error as? APIError) == .unauthorized, allowsSessionRenewal {
                await renewSessionAndRetryDetailUsage(
                    credentials: credentials,
                    range: range,
                    requestID: requestID,
                    generation: generation
                )
                return
            }
            DebugLog.write("detail usage load failed: \(DebugLog.errorCategory(error))")
            if (error as? APIError)?.isCompatibilityIssue == true {
                compatibilityNotice = "平台接口可能已更新"
                connectionStatus = .compatibility
                detailError = "平台接口可能已更新，请等待兼容修复"
            } else {
                detailError = "明细更新失败"
            }
            isDetailLoading = false
        }
    }

    private func renewSessionAndRetryDetailUsage(
        credentials: StoredCredentials,
        range: DetailUsageRange,
        requestID: Int,
        generation: Int
    ) async {
        DebugLog.write("detail usage access token expired; renewing session")
        do {
            let refreshed = try await api.refresh(using: credentials.refreshToken)
            guard isCurrentSession(generation), requestID == detailRequestID else { return }
            guard await saveCredentials(refreshed, generation: generation) else { return }
            cachedCredentials = refreshed
            await loadDetailUsage(range: range, requestID: requestID, generation: generation, allowsSessionRenewal: false)
        } catch {
            guard isCurrentSession(generation), requestID == detailRequestID else { return }
            DebugLog.write("detail usage session renewal failed: \(DebugLog.errorCategory(error))")
            if (error as? APIError)?.isCompatibilityIssue == true {
                compatibilityNotice = "平台接口可能已更新"
                connectionStatus = .compatibility
                detailError = "平台接口可能已更新，请等待兼容修复"
            } else {
                detailError = "明细更新失败"
            }
            isDetailLoading = false
        }
    }

    private static func detailSeries(
        from trend: [DashboardTrendPoint],
        range: DetailUsageRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (costs: [Double], labels: [String]) {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = calendar.timeZone
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let hourFormatter = DateFormatter()
        hourFormatter.locale = Locale(identifier: "en_US_POSIX")
        hourFormatter.timeZone = calendar.timeZone
        hourFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let displayHourFormatter = DateFormatter()
        displayHourFormatter.locale = Locale(identifier: "en_US_POSIX")
        displayHourFormatter.timeZone = calendar.timeZone
        displayHourFormatter.dateFormat = "HH:mm"

        let costForPrefix: (String) -> Double = { key in
            trend.first(where: { $0.date.hasPrefix(key) })?.actualCost ?? 0
        }
        let startOfToday = calendar.startOfDay(for: now)
        switch range {
        case .last24Hours:
            let currentHour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            let hours = (0..<24).compactMap { calendar.date(byAdding: .hour, value: $0 - 23, to: currentHour) }
            return (
                hours.map { costForPrefix(hourFormatter.string(from: $0)) },
                hours.map { displayHourFormatter.string(from: $0) }
            )
        case .yesterday:
            let yesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
            let hours = (0..<24).compactMap { calendar.date(byAdding: .hour, value: $0, to: yesterday) }
            return (
                hours.map { costForPrefix(hourFormatter.string(from: $0)) },
                hours.map { displayHourFormatter.string(from: $0) }
            )
        case .days7, .days30:
            let count = range == .days7 ? 7 : 30
            let dates = (0..<count).compactMap { calendar.date(byAdding: .day, value: $0 - (count - 1), to: startOfToday) }
            return (
                dates.map { costForPrefix(dateFormatter.string(from: $0)) },
                dates.map { Self.displayDate(dateFormatter.string(from: $0)) }
            )
        case .year:
            let monthFormatter = DateFormatter()
            monthFormatter.locale = Locale(identifier: "en_US_POSIX")
            monthFormatter.timeZone = calendar.timeZone
            monthFormatter.dateFormat = "yyyy-MM"
            let months = (0..<12).compactMap { calendar.date(byAdding: .month, value: $0 - 11, to: startOfToday) }
            let groupedCosts = trend.reduce(into: [String: Double]()) { result, point in
                let key = String(point.date.prefix(7))
                result[key, default: 0] += point.actualCost ?? 0
            }
            return (
                months.map { groupedCosts[monthFormatter.string(from: $0)] ?? 0 },
                months.map {
                    let year = calendar.component(.year, from: $0) % 100
                    let month = calendar.component(.month, from: $0)
                    return "\(year)/\(month)"
                }
            )
        }
    }

    private func renewSessionAndRetryDashboard(
        credentials: StoredCredentials,
        flashCycles: Int,
        requestID: Int,
        generation: Int
    ) async {
        DebugLog.write("dashboard access token expired; renewing session")
        do {
            let refreshed = try await api.refresh(using: credentials.refreshToken)
            guard isCurrentSession(generation), requestID == dashboardRequestID else {
                DebugLog.write("renewed session ignored as stale request")
                return
            }
            guard await saveCredentials(refreshed, generation: generation) else { return }
            cachedCredentials = refreshed
            await loadDashboard(
                flashCycles: flashCycles,
                requestID: requestID,
                generation: generation,
                allowsSessionRenewal: false
            )
        } catch {
            guard isCurrentSession(generation), requestID == dashboardRequestID else {
                DebugLog.write("session renewal error ignored as stale request")
                return
            }
            DebugLog.write("session renewal failed: \(DebugLog.errorCategory(error))")
            if (error as? APIError)?.isCompatibilityIssue == true {
                compatibilityNotice = "平台接口可能已更新"
                connectionStatus = .compatibility
            } else {
                connectionStatus = .offline
            }
            if (error as? APIError) == .unauthorized {
                await clearCredentials(generation: generation)
                cachedCredentials = nil
                isAuthenticated = false
                errorMessage = "登录状态已失效，请重新登录"
            } else {
                errorMessage = userFacingMessage(for: error, fallback: "登录续期失败，请稍后重试")
            }
            if isCurrentSession(generation) { isLoading = false }
        }
    }

    // Keychain calls can wait on macOS security services. Keep them off the
    // main actor so an unavailable keychain never freezes the floating panel.
    private func loadCredentials() async -> StoredCredentials? {
        await credentialStore.load()
    }

    private func saveCredentials(_ credentials: StoredCredentials, generation: Int) async -> Bool {
        guard isCurrentSession(generation) else { return false }
        await credentialStore.save(credentials)
        return isCurrentSession(generation)
    }

    private func clearCredentials(generation: Int) async {
        guard isCurrentSession(generation) else { return }
        await credentialStore.clear()
    }

    private func clearCredentialsInBackground() {
        credentialStore.clearInBackground()
    }

    private func triggerRefreshFlash(cycles: Int) {
        flashTask?.cancel()
        flashTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<cycles {
                refreshFlash = true
                try? await Task.sleep(nanoseconds: 500_000_000)
                refreshFlash = false
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func presentAuthenticatedPanel(generation: Int) async {
        guard isCurrentSession(generation) else { return }
        await fadeContent(to: 0)
        guard isCurrentSession(generation) else { return }
        isAuthenticated = true
        await loadDashboard(requestID: nextDashboardRequestID(), generation: generation)
        guard isCurrentSession(generation) else { return }
        await fadeContent(to: 1)
    }

    private func userFacingMessage(for error: Error, fallback: String) -> String {
        guard let apiError = error as? APIError else { return fallback }
        return apiError.localizedDescription
    }

    private func fadeContent(to opacity: Double) async {
        await MainActor.run {
            withAnimation(.easeInOut(duration: 0.14)) {
                contentOpacity = opacity
            }
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    private static func displayDate(_ raw: String) -> String {
        let parts = raw.split(separator: "-")
        guard parts.count >= 3 else { return raw }
        return "\(Int(parts[1]) ?? 0)/\(Int(parts[2]) ?? 0)"
    }

    private static func currentHourCost(from trend: [DashboardTrendPoint], now: Date = Date()) -> Double {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let calendar = Calendar.current

        return trend.first(where: { point in
            guard let timestamp = formatter.date(from: point.date) else { return false }
            return calendar.isDate(timestamp, equalTo: now, toGranularity: .hour)
        })?.actualCost ?? 0
    }
}

struct StoredCredentials: Codable, Sendable {
    let accessToken: String
    let refreshToken: String
}

struct SessionGeneration: Equatable {
    private(set) var value = 0

    mutating func advance() -> Int {
        value &+= 1
        return value
    }

    func isCurrent(_ generation: Int) -> Bool {
        generation == value
    }
}

// Security.framework calls can block. This queue keeps them off the main
// actor while preserving save/clear ordering across fast account changes.
final class SerializedKeychainStore: @unchecked Sendable {
    private let store: KeychainStore
    private let queue = DispatchQueue(label: "cn.icemagic.panel.keychain", qos: .userInitiated)

    init(store: KeychainStore) {
        self.store = store
    }

    func load() async -> StoredCredentials? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.store.load()) }
        }
    }

    func save(_ credentials: StoredCredentials) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.store.save(credentials)
                continuation.resume()
            }
        }
    }

    func clear() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.store.clear()
                continuation.resume()
            }
        }
    }

    func clearInBackground() {
        queue.async { self.store.clear() }
    }
}

struct APIEnvelope<T: Decodable>: Decodable {
    let code: Int?
    let message: String?
    let data: T?
}

struct LoginPayload: Decodable {
    let accessToken: String
    let refreshToken: String?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try Self.stringValue(from: container, key: .accessToken)
        refreshToken = try Self.optionalStringValue(from: container, key: .refreshToken)
    }

    private static func stringValue(from container: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) throws -> String {
        if let value = try? container.decode(String.self, forKey: key) { return value }
        if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
        throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Expected a string or number")
    }

    private static func optionalStringValue(from container: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) throws -> String? {
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) { return nil }
        if let value = try? container.decode(String.self, forKey: key) { return value }
        if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
        return nil
    }
}

struct UserProfile: Decodable {
    let balance: Double?
}

struct DashboardStats: Decodable {
    let balance: Double?
    let totalActualCost: Double?
    let totalTokens: Double?
    let todayActualCost: Double?
    let todayTokens: Double?
    let todayRequests: Int?
    enum CodingKeys: String, CodingKey {
        case balance
        case totalActualCost = "total_actual_cost"
        case totalTokens = "total_tokens"
        case todayActualCost = "today_actual_cost"
        case todayTokens = "today_tokens"
        case todayRequests = "today_requests"
    }

    var hasExpectedDashboardFields: Bool {
        totalActualCost != nil &&
        totalTokens != nil &&
        todayActualCost != nil &&
        todayTokens != nil &&
        todayRequests != nil
    }
}

struct DashboardTrendPoint: Decodable {
    let date: String
    let actualCost: Double?
    let totalTokens: Double?
    enum CodingKeys: String, CodingKey {
        case date
        case actualCost = "actual_cost"
        case totalTokens = "total_tokens"
    }
}

struct DashboardModel: Decodable, Identifiable {
    let model: String?
    let requests: Int?
    let totalTokens: Double?
    let actualCost: Double?

    var id: String { model ?? "unknown" }

    enum CodingKeys: String, CodingKey {
        case model, requests
        case totalTokens = "total_tokens"
        case actualCost = "actual_cost"
    }
}

struct DashboardModelsResponse: Decodable {
    let models: [DashboardModel]?
}

enum APIError: Error, Equatable {
    case invalidResponse
    case unauthorized
    case server(String)
    case endpointChanged
    case schemaChanged

    var isCompatibilityIssue: Bool {
        switch self {
        case .endpointChanged, .schemaChanged: return true
        default: return false
        }
    }

    var localizedDescription: String {
        switch self {
        case .invalidResponse: return "服务器返回的数据无法识别"
        case .unauthorized: return "账号或密码不正确"
        case .server(let message): return message
        case .endpointChanged, .schemaChanged: return "平台接口可能已更新"
        }
    }

    var diagnosticCategory: String {
        switch self {
        case .invalidResponse: return "invalid_response"
        case .unauthorized: return "unauthorized"
        case .server: return "server"
        case .endpointChanged: return "endpoint_changed"
        case .schemaChanged: return "schema_changed"
        }
    }
}

enum ServerMessage {
    static func sanitize(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        let printable = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
                ? Unicode.Scalar(0x20)!
                : scalar
        }))
        let normalized = printable
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !normalized.isEmpty else { return fallback }
        return String(normalized.prefix(160))
    }
}

final class IceMagicAPIClient {
    private let baseURL = "https://api.icemagic.cn/api/v1"
    private static let requestTimeout: TimeInterval = 20
    private let session: URLSession

    init(session: URLSession = IceMagicAPIClient.makeSession()) {
        self.session = session
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    func login(email: String, password: String) async throws -> StoredCredentials {
        let response = try await rawRequest("/auth/login", method: "POST", body: [
            "email": email,
            "password": password
        ])
        let payload = response["data"] as? [String: Any] ?? response
        guard let accessToken = stringValue(payload["access_token"]), !accessToken.isEmpty else {
            throw APIError.server("登录响应中没有 access_token")
        }
        guard let refreshToken = stringValue(payload["refresh_token"]), !refreshToken.isEmpty else {
            throw APIError.server("登录响应中没有 refresh_token")
        }
        return StoredCredentials(accessToken: accessToken, refreshToken: refreshToken)
    }

    func refresh(using refreshToken: String) async throws -> StoredCredentials {
        let result: LoginPayload = try await request("/auth/refresh", method: "POST", body: ["refresh_token": refreshToken])
        guard let refresh = result.refreshToken ?? Optional(refreshToken) else { throw APIError.invalidResponse }
        return StoredCredentials(accessToken: result.accessToken, refreshToken: refresh)
    }

    func me(accessToken: String) async throws -> UserProfile {
        try await request("/auth/me", accessToken: accessToken)
    }

    func dashboardStats(accessToken: String) async throws -> DashboardStats {
        let stats: DashboardStats = try await request("/usage/dashboard/stats", accessToken: accessToken)
        guard stats.hasExpectedDashboardFields else { throw APIError.schemaChanged }
        return stats
    }

    func dashboardTrend(accessToken: String) async throws -> [DashboardTrendPoint] {
        try await dashboardTrend(accessToken: accessToken, granularity: "day")
    }

    func dashboardHourlyTrend(accessToken: String) async throws -> [DashboardTrendPoint] {
        try await dashboardTrend(accessToken: accessToken, granularity: "hour")
    }

    func dashboardTrend(
        accessToken: String,
        startDate: String,
        endDate: String,
        granularity: String
    ) async throws -> [DashboardTrendPoint] {
        let result: TrendResponse = try await request(
            "/usage/dashboard/trend?start_date=\(startDate)&end_date=\(endDate)&granularity=\(granularity)",
            accessToken: accessToken
        )
        guard let trend = result.trend else { throw APIError.schemaChanged }
        return trend
    }

    func dashboardModels(
        accessToken: String,
        startDate: String,
        endDate: String
    ) async throws -> DashboardModelsResponse {
        let result: DashboardModelsResponse = try await request(
            "/usage/dashboard/models?start_date=\(startDate)&end_date=\(endDate)&model_source=requested",
            accessToken: accessToken
        )
        guard result.models != nil else { throw APIError.schemaChanged }
        return result
    }

    // The billing module receives normalized response data only. It never
    // reads the keychain and does not persist any access token or raw body.
    func billingPayload(path: String, accessToken: String) async throws -> Data {
        let object = try await rawRequest(path, accessToken: accessToken)
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func dashboardTrend(accessToken: String, granularity: String) async throws -> [DashboardTrendPoint] {
        let calendar = Calendar.current
        let end = Date()
        let start = calendar.date(byAdding: .day, value: -6, to: end) ?? end
        let trendStart = granularity == "hour"
            ? calendar.date(byAdding: .day, value: -1, to: end) ?? end
            : start
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return try await dashboardTrend(
            accessToken: accessToken,
            startDate: formatter.string(from: trendStart),
            endDate: formatter.string(from: end),
            granularity: granularity
        )
    }

    private func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil, accessToken: String? = nil) async throws -> T {
        let object = try await rawRequest(path, method: method, body: body, accessToken: accessToken)
        do {
            if let payload = object["data"] {
                let payloadData = try JSONSerialization.data(withJSONObject: payload)
                return try JSONDecoder().decode(T.self, from: payloadData)
            }
            let directData = try JSONSerialization.data(withJSONObject: object)
            return try JSONDecoder().decode(T.self, from: directData)
        } catch {
            DebugLog.write("response schema validation failed for \(path)")
            throw APIError.schemaChanged
        }
    }

    private func rawRequest(_ path: String, method: String = "GET", body: [String: String]? = nil, accessToken: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: baseURL + path)!)
        request.httpMethod = method
        request.timeoutInterval = Self.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("IceMagicPanel/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        if let accessToken { request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        DebugLog.write("response \(method) \(path) status=\(http.statusCode) type=\(http.value(forHTTPHeaderField: "Content-Type") ?? "unknown") bytes=\(data.count)")
        if http.statusCode == 401 { throw APIError.unauthorized }
        if [404, 405, 410].contains(http.statusCode) { throw APIError.endpointChanged }
        guard (200..<300).contains(http.statusCode) else {
            let message = Self.serverMessage(from: data, fallback: "服务器暂时无法处理请求")
            throw APIError.server("请求失败（HTTP \(http.statusCode)）：\(message)")
        }
        let object: [String: Any]
        do {
            guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw APIError.invalidResponse
            }
            object = decoded
            DebugLog.write("response JSON keys=\(object.keys.sorted().joined(separator: ","))")
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.invalidResponse
        }
        if let rawCode = object["code"] {
            let code: Int?
            if let number = rawCode as? NSNumber {
                code = number.intValue
            } else if let string = rawCode as? String {
                code = Int(string)
            } else {
                code = nil
            }
            if let code, code != 0 {
                throw APIError.server(ServerMessage.sanitize(object["message"] as? String, fallback: "请求失败"))
            }
        }
        return object
    }

    private static func serverMessage(from data: Data, fallback: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return fallback
        }
        return ServerMessage.sanitize(object["message"] as? String, fallback: fallback)
    }

    private func stringValue(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }
}

struct TrendResponse: Decodable {
    let trend: [DashboardTrendPoint]?
}

final class KeychainStore: @unchecked Sendable {
    private let service = "cn.icemagic.panel"
    private let account = "session"

    func save(_ credentials: StoredCredentials) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        SecItemAdd(item as CFDictionary, nil)
    }

    func load() -> StoredCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data {
            return try? JSONDecoder().decode(StoredCredentials.self, from: data)
        }

        return nil
    }

    func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct WindowAccessor: NSViewRepresentable {
    let state: PanelState

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            state.panelWindow = view.window
            state.applyWindowLevel()
            view.window?.isOpaque = false
            view.window?.backgroundColor = .clear
            view.window?.hasShadow = true
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

final class MetricHoverTrackingView: NSView {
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

final class TooltipTrackingView: NSView {
    var onChange: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        addTrackingArea(NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil))
        super.updateTrackingAreas()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func mouseEntered(with event: NSEvent) {
        onChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onChange?(false)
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
                        .frame(width: 118, alignment: .leading)
                    Spacer()
                    Text("可用")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(balanceColor)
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

private func formatTokens(_ value: Double) -> String {
    if value >= 1_000_000_000 { return String(format: "%.2fB", value / 1_000_000_000) }
    if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
    if value >= 1_000 { return String(format: "%.1fK", value / 1_000) }
    return String(format: "%.0f", value)
}

private func formatCurrency(_ value: Double) -> String {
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
