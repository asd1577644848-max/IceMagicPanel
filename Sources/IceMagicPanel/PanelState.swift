import AppKit
import SwiftUI
import Combine

@MainActor
final class PanelState: ObservableObject {
    @Published var balance = 0.0
    @Published var todayCost = 0.0
    @Published var todayTokens = 0.0
    @Published var recentHourCost: Double?
    @Published var outputSpeed: OutputSpeedSnapshot?
    @Published var outputSpeedError: String?
    @Published private(set) var outputSpeedSelection = OutputSpeedKeySelection()
    var outputSpeedKeyName: String { outputSpeedSelection.name }
    @Published var cumulativeCost: Double?
    @Published var cumulativeTokens: Double?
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
    private var outputSpeedTask: Task<Void, Never>?
    private let api = IceMagicAPIClient()
    private let credentialStore = SerializedKeychainStore(store: KeychainStore())
    private let sessionRefresh = SessionRefreshCoordinator()
    private var cachedCredentials: StoredCredentials?
    private var flashTask: Task<Void, Never>?
    private var sessionRestoreTask: Task<Void, Never>?
    private var dashboardTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var hourlyTask: Task<Void, Never>?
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
        outputSpeedTask?.cancel()
        flashTask?.cancel()
        sessionRestoreTask?.cancel()
        dashboardTask?.cancel()
        detailTask?.cancel()
        hourlyTask?.cancel()
    }

    func refresh(manual: Bool = false) {
        dashboardTask?.cancel()
        let requestID = nextDashboardRequestID()
        let generation = sessionGeneration.value
        dashboardTask = Task { await loadDashboard(flashCycles: manual ? 3 : 1, requestID: requestID, generation: generation) }
    }

    private func refreshOutputSpeed() {
        guard isAuthenticated, let credentials = cachedCredentials, outputSpeedTask == nil else { return }
        let generation = sessionGeneration.value
        let selection = outputSpeedSelection
        outputSpeedTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.isCurrentSession(generation), selection.revision == self.outputSpeedSelection.revision { self.outputSpeedTask = nil } }
            do {
                let service = OutputSpeedService(api: self.api, keyName: selection.name)
                // Revalidate against this authenticated account; no fallback by name
                // once bound. Renames retain identity, deletion requires reselection.
                let key = try await service.resolveKey(accessToken: credentials.accessToken, boundID: selection.keyID)
                guard self.isCurrentSession(generation), selection.revision == self.outputSpeedSelection.revision, !Task.isCancelled else { return }
                self.outputSpeedSelection.bind(id: key.id, name: key.name)
                let (_, snapshot) = try await service.load(accessToken: credentials.accessToken, keyID: key.id)
                guard self.isCurrentSession(generation), selection.revision == self.outputSpeedSelection.revision, !Task.isCancelled else { return }
                self.outputSpeed = snapshot
                self.outputSpeedError = nil
                DebugLog.write("output speed loaded validSamples=\(snapshot.samples.count) complete=\(snapshot.windowComplete)")
            } catch {
                guard self.isCurrentSession(generation), selection.revision == self.outputSpeedSelection.revision, !Task.isCancelled else { return }
                // Supplemental polling never renews, clears, or saves credentials.
                // The existing main refresh owns session recovery.
                self.outputSpeedError = (error as? RemoteBillingError) == nil
                    ? "速度更新失败，保留上次结果；登录续期由主刷新处理"
                    : (selection.keyID == nil ? "未找到唯一的测速 Key：\(selection.name)，请检查名称或重名" : "绑定的测速 Key 已不可用，请在菜单中重新选择；不会自动切到其他 Key")
                DebugLog.write("output speed failed: \(DebugLog.errorCategory(error))")
            }
        }
    }

    func selectOutputSpeedKey(_ name: String) {
        guard outputSpeedSelection.select(name) else { return }
        outputSpeedTask?.cancel()
        outputSpeedTask = nil
        outputSpeed = nil
        outputSpeedError = nil
        refreshOutputSpeed()
    }

    // The task billing window is allowed to use the already-authenticated
    // session, but it never receives Keychain access or persists token data.
    func loadCodexBillingRemote(selection: TaskUsageSelection) async throws -> RemoteBillingSnapshot {
        let generation = sessionGeneration.value
        let credentials: StoredCredentials?
        if let cachedCredentials {
            credentials = cachedCredentials
        } else {
            credentials = await loadCredentials()
        }
        guard isCurrentSession(generation), let credentials else { throw APIError.unauthorized }
        do {
            let remote = try await RemoteBillingService(api: api).load(accessToken: credentials.accessToken, selection: selection)
            try Task.checkCancellation()
            guard isCurrentSession(generation) else { throw CancellationError() }
            return remote
        } catch let error as APIError where error == .unauthorized {
            let refreshed = try await refreshedCredentials(credentials, generation: generation)
            try Task.checkCancellation()
            let remote = try await RemoteBillingService(api: api).load(accessToken: refreshed.accessToken, selection: selection)
            try Task.checkCancellation()
            guard isCurrentSession(generation) else { throw CancellationError() }
            return remote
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
        PanelWindowPolicy.apply(to: panelWindow, pinned: isPinned, locked: isPositionLocked)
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
            let refreshed = try await refreshedCredentials(credentials, generation: generation)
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
        sessionRefresh.invalidate()
        dashboardTask?.cancel()
        detailTask?.cancel()
        hourlyTask?.cancel()
        outputSpeedTask?.cancel()
        outputSpeedTask = nil
        outputSpeed = nil
        outputSpeedError = nil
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
            // Speed follows the dashboard's selected refresh interval.
            refreshOutputSpeed()
            triggerRefreshFlash(cycles: flashCycles)
            if showingDetails {
                refreshDetailUsage()
            }

            // The hourly metric is supplemental. Do not make the main panel
            // wait for a slower or temporarily unavailable hourly response.
            let api = self.api
            let accessToken = credentials.accessToken
            hourlyTask?.cancel()
            hourlyTask = Task { @MainActor [weak self] in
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
        detailTask?.cancel()
        detailRequestID &+= 1
        let requestID = detailRequestID
        let range = detailRange
        let generation = sessionGeneration.value
        detailTask = Task { await loadDetailUsage(range: range, requestID: requestID, generation: generation) }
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
            _ = try await refreshedCredentials(credentials, generation: generation)
            guard isCurrentSession(generation), requestID == detailRequestID else { return }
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
            _ = try await refreshedCredentials(credentials, generation: generation)
            guard isCurrentSession(generation), requestID == dashboardRequestID else {
                DebugLog.write("renewed session ignored as stale request")
                return
            }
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

    private func refreshedCredentials(_ credentials: StoredCredentials, generation: Int) async throws -> StoredCredentials {
        guard isCurrentSession(generation) else { throw CancellationError() }
        if let current = cachedCredentials, current.accessToken != credentials.accessToken { return current }
        return try await sessionRefresh.refresh(credentials: credentials, generation: generation) { [weak self] in
            guard let self, self.isCurrentSession(generation) else { throw CancellationError() }
            let refreshed = try await self.api.refresh(using: credentials.refreshToken)
            try Task.checkCancellation()
            guard self.isCurrentSession(generation),
                  await self.saveCredentials(refreshed, generation: generation) else { throw CancellationError() }
            try Task.checkCancellation()
            guard self.isCurrentSession(generation) else { throw CancellationError() }
            self.cachedCredentials = refreshed
            return refreshed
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
