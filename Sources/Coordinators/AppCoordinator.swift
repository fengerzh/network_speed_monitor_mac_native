import Cocoa
import HotKey

/// 简化的应用协调器
@MainActor
class AppCoordinator: NSObject {
    // MARK: - Properties
    private var window: NSWindow?
    private var speedPanel: SpeedPanelView?
    private var statusItem: NSStatusItem?
    private var hotKey: HotKey?
    private var coffeeHotKey: HotKey?
    private var sleepHotKey: HotKey?
    private var coffeeMenuItem: NSMenuItem?
    private var timer: Timer?
    private var lastRx: UInt64 = 0
    private var lastTx: UInt64 = 0
    private var globalMouseMonitor: Any?
    private var preferencesWindowController: PreferencesWindowController?
    private var isHiddenByHotKey: Bool = false  // 标记是否由热键隐藏

    private let powerManagement = PowerManagementService.shared
    private let preferencesManager = UserPreferencesManager()
    private let networkMonitor = NetworkMonitorService.shared
    private let perAppNetworkMonitor = PerAppNetworkMonitor.shared

    // MARK: - Menu items
    private var topAppsMenu: NSMenu?

    // MARK: - Initialization
    override init() {
        Logger.shared.info("AppCoordinator initialized")
    }
    
    // MARK: - Lifecycle
    func start() {
        Logger.shared.info("Starting application coordinator")

        setupMenuBar()
        setupWindow()
        setupHotKeys()
        startMonitoring()
        startNetworkMonitoring()

        Logger.shared.info("Application coordinator started successfully")

        // 监听偏好设置变更
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(preferencesDidChange(_:)),
            name: .userPreferencesDidChange,
            object: nil
        )
    }

    func stop() {
        Logger.shared.info("Stopping application coordinator")

        timer?.invalidate()
        timer = nil

        powerManagement.cleanup()
        stopNetworkMonitoring()

        hotKey = nil
        coffeeHotKey = nil
        sleepHotKey = nil

        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }

        preferencesWindowController?.close()
        preferencesWindowController = nil

        NotificationCenter.default.removeObserver(self)

        Logger.shared.info("Application coordinator stopped")
    }
    
    // MARK: - Setup Methods
    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem?.button {
            if let iconPath = Bundle.main.path(forResource: AppConfiguration.Resources.menuIcon, ofType: "png"),
               let image = NSImage(contentsOfFile: iconPath) {
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "📊"
            }
        }

        let menu = NSMenu()
        menu.delegate = self

        // Per-app network submenu
        if preferencesManager.preferences.enabledMetrics.perAppNetworkDisplay {
            setupTopAppsMenu(menu)
        }

        coffeeMenuItem = NSMenuItem(title: "咖啡", action: #selector(toggleCoffee), keyEquivalent: "")
        coffeeMenuItem?.target = self
        menu.addItem(coffeeMenuItem!)

        let sleepMenuItem = NSMenuItem(title: "立即睡眠", action: #selector(sleepMac), keyEquivalent: "s")
        sleepMenuItem.keyEquivalentModifierMask = [.command, .option, .control]
        sleepMenuItem.target = self
        menu.addItem(sleepMenuItem)

        menu.addItem(NSMenuItem.separator())

        let preferencesMenuItem = NSMenuItem(title: "偏好设置...", action: #selector(showPreferences), keyEquivalent: ",")
        preferencesMenuItem.target = self
        menu.addItem(preferencesMenuItem)

        let aboutMenuItem = NSMenuItem(title: "关于", action: #selector(showAbout), keyEquivalent: "")
        aboutMenuItem.target = self
        menu.addItem(aboutMenuItem)

        let quitMenuItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitMenuItem.target = self
        menu.addItem(quitMenuItem)

        statusItem?.menu = menu
    }

    private func setupWindow() {
        let width = AppConfiguration.UI.windowWidth
        let height = AppConfiguration.UI.windowHeight
        let margin = AppConfiguration.UI.windowMargin

        guard let screen = NSScreen.main else { return }

        let windowRect = NSRect(
            x: screen.frame.maxX - width - margin,
            y: screen.frame.maxY - height - margin,
            width: width,
            height: height
        )

        window = NSWindow(
            contentRect: windowRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window?.level = .floating
        window?.isOpaque = false
        window?.backgroundColor = .clear
        window?.hasShadow = true
        window?.isMovable = false
        window?.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        speedPanel = SpeedPanelView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        speedPanel?.userPreferences = preferencesManager.preferences
        speedPanel?.onMouseEntered = { [weak self] in
            self?.hideWindowOnHover()
        }

        window?.contentView = speedPanel
        window?.orderFront(nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(adjustWindowPosition),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    private func setupHotKeys() {
        hotKey = HotKey(key: .t, modifiers: [.control, .option, .command])
        hotKey?.keyDownHandler = { [weak self] in
            self?.toggleWindowVisibility()
        }

        coffeeHotKey = HotKey(key: .k, modifiers: [.control, .option, .command])
        coffeeHotKey?.keyDownHandler = { [weak self] in
            self?.toggleCoffee()
        }

        sleepHotKey = HotKey(key: .s, modifiers: [.control, .option, .command])
        sleepHotKey?.keyDownHandler = { [weak self] in
            self?.sleepMac()
        }
    }

    private func startMonitoring() {
        (lastRx, lastTx) = SystemMonitor.getNetworkBytes()
        let interval = preferencesManager.preferences.updateInterval
        timer = Timer.scheduledTimer(timeInterval: interval, target: self, selector: #selector(updateAll), userInfo: nil, repeats: true)
        updateAll()
    }

    private func restartMonitoring() {
        timer?.invalidate()
        startMonitoring()
    }
    
    private func startNetworkMonitoring() {
        if preferencesManager.preferences.enabledMetrics.networkAutoSwitch {
            networkMonitor.startMonitoring()
            Logger.shared.info("Network auto-switch monitoring started")
        }
    }
    
    private func stopNetworkMonitoring() {
        if networkMonitor.isMonitoring {
            networkMonitor.stopMonitoring()
            Logger.shared.info("Network auto-switch monitoring stopped")
        }
    }
    
    // MARK: - Per-App Network Menu

    private func setupTopAppsMenu(_ menu: NSMenu) {
        let topAppsSubmenu = NSMenu()
        let topAppsItem = NSMenuItem(title: "网络活动", action: nil, keyEquivalent: "")
        topAppsItem.submenu = topAppsSubmenu
        topAppsItem.toolTip = "当前网络最活跃的 App"
        menu.addItem(topAppsItem)
        menu.addItem(NSMenuItem.separator())

        topAppsMenu = topAppsSubmenu
        populateTopAppsMenu()
    }

    /// 填充 Top Apps 子菜单内容
    private func populateTopAppsMenu() {
        guard let submenu = topAppsMenu else { return }

        // 立即显示加载状态，避免阻塞菜单打开
        submenu.removeAllItems()
        let loadingItem = NSMenuItem(title: "正在加载...", action: nil, keyEquivalent: "")
        loadingItem.isEnabled = false
        submenu.addItem(loadingItem)

        // 在后台线程执行 nettop
        let monitor = perAppNetworkMonitor
        Task.detached { [weak self, monitor] in
            let result = monitor.fetchTopApps(limit: 5)
            guard let self = self else { return }

            // 回到主线程更新 UI
            await MainActor.run {
                self.renderTopAppsMenu(result: result, submenu: submenu)
            }
        }
    }

    /// 渲染 Top Apps 菜单内容（主线程调用）
    private func renderTopAppsMenu(result: Result<[PerAppTrafficInfo], AppError>?, submenu: NSMenu) {
        submenu.removeAllItems()

        guard let result = result else {
            let emptyItem = NSMenuItem(title: "无数据", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            submenu.addItem(emptyItem)
            return
        }

        switch result {
        case .success(let apps):
            if apps.isEmpty {
                let emptyItem = NSMenuItem(title: "无网络活动", action: nil, keyEquivalent: "")
                emptyItem.isEnabled = false
                submenu.addItem(emptyItem)
            } else {
                for app in apps {
                    let item = NSMenuItem(title: formatAppMenuItem(app), action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    if let icon = app.icon {
                        item.image = icon.resized(to: NSSize(width: 16, height: 16))
                    }
                    submenu.addItem(item)
                }
            }

        case .failure(let error):
            let errorItem = NSMenuItem(title: "获取失败: \(error.localizedDescription)", action: nil, keyEquivalent: "")
            errorItem.isEnabled = false
            submenu.addItem(errorItem)
        }
    }

    /// 格式化 App 菜单项文本
    private func formatAppMenuItem(_ app: PerAppTrafficInfo) -> String {
        let inStr = SystemMetricsFormatter.formatSpeed(Double(app.bytesIn))
        let outStr = SystemMetricsFormatter.formatSpeed(Double(app.bytesOut))
        return "\(app.name)  ↓\(inStr) ↑\(outStr)"
    }

    // MARK: - Action Handlers
    @objc private func updateAll() {
        guard let speedPanel = speedPanel else { return }

        // 时间
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        speedPanel.timeString = formatter.string(from: Date())

        // 网速
        let (rx, tx) = SystemMonitor.getNetworkBytes()
        var downloadSpeed: Double? = nil
        var uploadSpeed: Double? = nil

        if rx >= lastRx && tx >= lastTx && (lastRx != 0 || lastTx != 0) {
            let interval = preferencesManager.preferences.updateInterval
            downloadSpeed = Double(rx - lastRx) / interval
            uploadSpeed = Double(tx - lastTx) / interval
        }

        lastRx = rx
        lastTx = tx

        if let down = downloadSpeed, let up = uploadSpeed {
            speedPanel.downloadSpeed = SystemMonitor.formatSpeed(down)
            speedPanel.uploadSpeed = SystemMonitor.formatSpeed(up)
        } else {
            speedPanel.downloadSpeed = "--"
            speedPanel.uploadSpeed = "--"
        }

        // CPU使用率
        speedPanel.cpuUsage = SystemMonitor.getSystemCPUUsage()

        // 内存使用
        let (_, used) = SystemMonitor.getMemoryInfo()
        let gb = 1024.0 * 1024.0 * 1024.0
        let usedGB = Double(used) / gb
        speedPanel.memoryUsage = String(format: "%.2f GB", usedGB)

        // 电池电量
        speedPanel.batteryLevel = SystemMonitor.getBatteryLevel()

        // 咖啡模式状态
        speedPanel.showCoffee = powerManagement.isCoffeeModeEnabled
    }

    private func toggleWindowVisibility() {
        guard let window = window else { return }

        if window.isVisible {
            window.orderOut(nil)
            isHiddenByHotKey = true  // 标记为热键隐藏
        } else {
            window.orderFront(nil)
            isHiddenByHotKey = false
            // 清除可能存在的鼠标监控
            if let monitor = globalMouseMonitor {
                NSEvent.removeMonitor(monitor)
                globalMouseMonitor = nil
            }
        }
    }

    private func hideWindowOnHover() {
        guard let window = window else { return }
        
        // 如果已经是热键隐藏状态，不要重复隐藏
        if isHiddenByHotKey {
            return
        }

        window.orderOut(nil)

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self = self, let window = self.window else { return }

            let mouseLocation = NSEvent.mouseLocation
            let windowFrame = window.frame

            if !windowFrame.contains(mouseLocation) {
                Task { @MainActor in
                    window.orderFront(nil)
                    self.isHiddenByHotKey = false
                    if let monitor = self.globalMouseMonitor {
                        NSEvent.removeMonitor(monitor)
                        self.globalMouseMonitor = nil
                    }
                }
            }
        }
    }

    @objc private func toggleCoffee() {
        let result = powerManagement.toggleCoffeeMode()

        switch result {
        case .success(let enabled):
            coffeeMenuItem?.state = enabled ? .on : .off
            speedPanel?.showCoffee = enabled
            Logger.shared.info("Coffee mode toggled: \(enabled)")

        case .failure(let error):
            Logger.shared.logError(error)
        }
    }

    /// 全局热键 ⌃⌥⌘S / 菜单「立即睡眠」：整机睡眠
    /// 用 osascript System Events（显式睡眠，咖啡模式 PreventSystemSleep 断言拦不住它）；
    /// 首次触发会弹一次「NetworkSpeedMonitor 想要控制系统事件」的自动化授权，允许后永久生效。
    @objc private func sleepMac() {
        Logger.shared.info("Sleep triggered via hotkey/menu")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "tell application \"System Events\" to sleep"]

        do {
            try process.run()
            Logger.shared.info("Sleep command sent")
        } catch {
            Logger.shared.error("Failed to send sleep command: \(error.localizedDescription)")
        }
    }

    @objc private func showPreferences() {
        if preferencesWindowController == nil {
            preferencesWindowController = PreferencesWindowController(preferencesManager: preferencesManager)
        }

        preferencesWindowController?.showWindow(nil)
        preferencesWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = AppConfiguration.appName
        alert.informativeText = "版本号：\(AppConfiguration.appVersion)"
        alert.addButton(withTitle: "确定")
        alert.runModal()
    }

    @objc private func quitApp() {
        stop()
        NSApplication.shared.terminate(nil)
    }

    @objc private func adjustWindowPosition() {
        guard let window = window, let screen = NSScreen.main else { return }

        let width = window.frame.width
        let height = window.frame.height
        let margin = AppConfiguration.UI.windowMargin

        let newOrigin = NSPoint(
            x: screen.frame.maxX - width - margin,
            y: screen.frame.maxY - height - margin
        )

        window.setFrameOrigin(newOrigin)
    }

    @objc private func preferencesDidChange(_ notification: Notification) {
        Logger.shared.info("Preferences changed, updating application")

        // 更新SpeedPanel的用户偏好设置
        speedPanel?.userPreferences = preferencesManager.preferences

        // 重启监控以应用新的刷新间隔
        restartMonitoring()

        // 更新窗口置顶设置
        if let window = window {
            if preferencesManager.preferences.windowAlwaysOnTop {
                window.level = .floating
            } else {
                window.level = .normal
            }
        }

        // 处理偏好设置变更
        if let userInfo = notification.userInfo,
           let preferences = userInfo["preferences"] as? UserPreferences {
            // 处理网络自动切换设置的变更
            if preferences.enabledMetrics.networkAutoSwitch {
                startNetworkMonitoring()
            } else {
                stopNetworkMonitoring()
            }

            // 更新 per-app 网络显示
            togglePerAppNetworkMenu(enabled: preferences.enabledMetrics.perAppNetworkDisplay)
        }

        // 更新UI以反映新的偏好设置
        updateAll()
    }

    /// 动态添加/移除 per-app 网络菜单
    private func togglePerAppNetworkMenu(enabled: Bool) {
        guard let menu = statusItem?.menu else { return }

        if enabled && topAppsMenu == nil {
            // 重新创建菜单项
            // 找到 "网络活动" 应该插入的位置（在 coffee 之后，separator 之前）
            setupTopAppsMenu(menu)
        } else if !enabled && topAppsMenu != nil {
            // 移除 "网络活动" 菜单项
            if let item = menu.items.first(where: { $0.submenu === topAppsMenu }) {
                menu.removeItem(item)
            }
            topAppsMenu = nil
        }
    }
}

// MARK: - NSMenuDelegate

extension AppCoordinator: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        populateTopAppsMenu()
    }
}

// MARK: - NSImage Resize Helper

extension NSImage {
    func resized(to newSize: NSSize) -> NSImage {
        let newImage = NSImage(size: newSize)
        newImage.lockFocus()
        draw(
            in: NSRect(origin: .zero, size: newSize),
            from: NSRect(origin: .zero, size: self.size),
            operation: .copy,
            fraction: 1.0
        )
        newImage.unlockFocus()
        return newImage
    }
}
