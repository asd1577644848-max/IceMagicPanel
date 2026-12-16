import AppKit
import SwiftUI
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
        if let billingError = error as? RemoteBillingError, billingError == .targetKeyNotFound {
            return "speed_key_missing_or_ambiguous"
        }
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
    private var speedKeyItem: NSMenuItem?
    private var taskUsageWindowController: TaskUsageWindowController?
    private var stateObservation: AnyCancellable?
    private let state = PanelState()
    private var moveObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let hostingView = PanelHostingView(rootView: PanelView(state: state))

        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 250),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "icemagic"
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = hostingView
        self.panel = panel
        state.panelWindow = panel
        state.applyWindowLevel()
        restorePanelOrigin(panel)
        panel.makeKeyAndOrderFront(nil)
        // Initial login/Keychain authorization may require app activation.
        // Do this once at launch, never on routine polling or pin changes.
        NSApp.activate(ignoringOtherApps: true)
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

    func applicationDidBecomeActive(_ notification: Notification) {
        state.applyWindowLevel()
    }

    func applicationDidResignActive(_ notification: Notification) {
        state.applyWindowLevel()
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

        let speedKey = NSMenuItem(title: "测速 API Key", action: nil, keyEquivalent: "")
        let speedMenu = NSMenu()
        for name in ["BOM超业务专用", "Mac Mini Codex"] {
            let choice = NSMenuItem(title: name, action: #selector(selectSpeedKey(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = name
            speedMenu.addItem(choice)
        }
        speedMenu.addItem(.separator())
        let customKey = NSMenuItem(title: "其他名称…", action: #selector(enterSpeedKey), keyEquivalent: "")
        customKey.target = self
        speedMenu.addItem(customKey)
        speedKey.submenu = speedMenu
        menu.addItem(speedKey)
        speedKeyItem = speedKey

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
        speedKeyItem?.title = "测速 API Key：\(state.outputSpeedKeyName)"
        for item in speedKeyItem?.submenu?.items ?? [] {
            item.state = (item.representedObject as? String) == state.outputSpeedKeyName ? .on : .off
        }
    }

    @objc private func selectSpeedKey(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        state.selectOutputSpeedKey(name)
    }

    @objc private func enterSpeedKey() {
        let alert = NSAlert()
        alert.messageText = "选择测速 API Key"
        alert.informativeText = "填写平台上的 API Key 名称，不是密钥。只影响测速，不改变 Codex 任务费用的统计口径。"
        let field = NSTextField(string: state.outputSpeedKeyName)
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let name = OutputSpeedKeySelection.cleaned(field.stringValue) else {
            let error = NSAlert()
            error.messageText = "名称无效"
            error.informativeText = "请输入 1–120 个字符的名称，不能包含换行或控制字符。"
            error.runModal()
            return
        }
        state.selectOutputSpeedKey(name)
    }

    @objc private func togglePanel() {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
            showHideItem?.title = "显示小组件"
        } else {
            state.applyWindowLevel()
            panel.makeKeyAndOrderFront(nil)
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
    // A utility panel must not become the application's main document window.
    override var canBecomeMain: Bool { false }
}

final class PanelHostingView<Content: View>: NSHostingView<Content> {
    // Controls remain clickable on the first click while another app is active.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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
