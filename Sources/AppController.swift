import AppKit
import Foundation
import ServiceManagement
import SwiftUI

/// 菜单栏应用核心控制器：管理状态栏、现代化 SwiftUI Popover、独立悬浮窗、右键快捷菜单及核心控温状态机
final class AppController: NSObject, NSPopoverDelegate, NSWindowDelegate, NSMenuDelegate, DashboardActionDelegate {
    private enum PrefKeys {
        static let displayStyle = "displayStyle"
        static let autoRestoreOnLaunch = "autoRestoreOnLaunch"
        static let savedBatteryLimit = "savedBatteryLimit"
        static let savedThermalProfile = "savedThermalProfile"
        static let savedEcFanMode = "savedEcFanMode"
        static let autoEcThermalAssist = "autoEcThermalAssist"
    }

    private let bridge = SystemBridge.shared
    private let defaults = UserDefaults.standard
    private let cpuSampler = CpuLoadSampler()
    private let autoGovernor = AutoGovernor()
    private let powerEstimator = CpuPowerEstimator()
    private let store = TelemetryStore()

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var detachedPanel: NSPanel?
    private let contextMenu = NSMenu()
    private var tickTimer: Timer?
    private var tickCounter: Int = 0
    private var wakeVerifyWorkItems: [DispatchWorkItem] = []

    // EC 临时增风协同状态（手动一键速冷 / 高温自动借调 0x15，统一收口防冲突）
    private var ecBoostOverlay: EcBoostOverlayKind = .none
    private var ecBoostRestoreMode: EcFanMode = .quiet
    private var ecBoostElapsedSec: Int = 0
    private var ecBoostS0CoolSec: Int = 0
    private var autoEcHotStreak: Int = 0
    private var autoEcCooldownSec: Int = 0
    private let manualQuickCoolMinSec: Int = 6
    private let manualQuickCoolMaxSec: Int = 60
    private let autoEcAssistS0CoolMaxSec: Int = 45

    // 实时遥测缓存
    private var battery = BatteryTelemetry()
    private var thermal = ThermalTelemetry()
    private var cpuSnapshot = CpuLoadSnapshot()
    private var cpuPower = CpuPowerSnapshot()
    private var isAutoQuietActive = false
    private var mode = YogaMode.smart
    private var capture: PowerCapture?
    private var captureURL: URL?
    private var policy = ""
    private var lastSource: Bool?
    private var lastErrorMessage: String?

    private var autoEcThermalAssistEnabled: Bool {
        get {
            if defaults.object(forKey: PrefKeys.autoEcThermalAssist) == nil { return false }
            return defaults.bool(forKey: PrefKeys.autoEcThermalAssist)
        }
        set { defaults.set(newValue, forKey: PrefKeys.autoEcThermalAssist) }
    }

    private var currentDisplayStyle: StatusBarDisplayStyle {
        get {
            let raw = defaults.string(forKey: PrefKeys.displayStyle) ?? ""
            return StatusBarDisplayStyle(rawValue: raw) ?? .withCpuPower
        }
        set { defaults.set(newValue.rawValue, forKey: PrefKeys.displayStyle) }
    }

    private var autoRestoreOnLaunch: Bool {
        get {
            if defaults.object(forKey: PrefKeys.autoRestoreOnLaunch) == nil { return true }
            return defaults.bool(forKey: PrefKeys.autoRestoreOnLaunch)
        }
        set { defaults.set(newValue, forKey: PrefKeys.autoRestoreOnLaunch) }
    }

    // MARK: - 生命周期

    func start() {
        store.actionDelegate = self
        store.isDemoMode = bridge.isDemoMode
        store.historyProvider = { [weak self] window in
            guard let self = self else { return ([], PowerWindowStats()) }
            return (self.powerEstimator.samples(for: window), self.powerEstimator.stats(for: window))
        }

        setupStatusItem()
        setupPopover()
        cpuSnapshot = bridge.isDemoMode ? bridge.makeDemoCpuLoadSnapshot() : cpuSampler.sample()
        mode = YogaMode(rawValue: defaults.string(forKey: "yogaMode") ?? "") ?? .smart
        if mode == .manual {
            applySavedConfigIfNeededOnLaunch()
        } else {
            refreshAllTelemetry(recordPowerPoint: true)
        }
        // 演示模式下预填充 25 秒历史点，打开界面立即可见流畅实时曲线
        if bridge.isDemoMode {
            seedDemoPowerHistory()
        }
        startTickTimer()
        registerSleepWakeObservers()

        // 若传入 --open-window（测试/快捷启动用），启动后自动打开独立悬浮窗
        if ProcessInfo.processInfo.arguments.contains("--open-window") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.openDetachedWindow()
            }
        }
    }

    /// 应用退出前清理临时 EC 增风覆盖，避免把 EC 遗留在 0x15 高转档
    func prepareForTermination() {
        cancelPendingWakeVerify()
        _ = bridge.applyBatteryGPU(false)
        lastSource = nil
        finishCapture()
        cancelEcBoostOverlay(restoreHardware: true)
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        contextMenu.autoenablesItems = false
        contextMenu.delegate = self
    }

    private func setupPopover() {
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        let hosting = NSHostingController(rootView: DashboardView(store: store))
        pop.contentViewController = hosting
        popover = pop
    }

    private func startTickTimer() {
        // 统一使用 1 秒节拍：每秒采样真实 CPU 忙率、计算 CPU 实时功率并推进自动调频与 EC 状态机
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.handleOneSecondTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func registerSleepWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(
            self,
            selector: #selector(handleSystemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    @objc private func handleSystemWillSleep() {
        cancelPendingWakeVerify()
        _ = bridge.applyBatteryGPU(false)
        lastSource = nil
        finishCapture()
        cancelEcBoostOverlay(restoreHardware: true)
        cpuSampler.reset()
        autoGovernor.resetToQuiet()
        powerEstimator.resetSmoothing()
    }

    @objc private func handleSystemWake() {
        cancelPendingWakeVerify()
        cpuSampler.reset()
        autoGovernor.resetToQuiet()
        powerEstimator.resetSmoothing()

        bridge.resetPLD()
        if mode == .manual && autoRestoreOnLaunch {
            restoreSavedThermalAndEc(verifyBatteryLimit: false)
            // 内核 PreSleep 会降至 710.4 MHz 且 PostWake 跳过 gov=0，醒后 +1.5s 与 +4.0s 双重复核确保万无一失
            for (idx, delay) in [1.5, 4.0].enumerated() {
                let verifyBattery = (idx == 0)
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, self.autoRestoreOnLaunch else { return }
                    self.verifyAndHealAfterWake(verifyBatteryLimit: verifyBattery)
                }
                wakeVerifyWorkItems.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
        refreshAllTelemetry(recordPowerPoint: true)
    }

    private func cancelPendingWakeVerify() {
        wakeVerifyWorkItems.forEach { $0.cancel() }
        wakeVerifyWorkItems.removeAll()
    }

    private func applySavedConfigIfNeededOnLaunch() {
        guard autoRestoreOnLaunch else {
            isAutoQuietActive = false
            refreshAllTelemetry(recordPowerPoint: true)
            return
        }
        battery = bridge.readBatteryTelemetry()
        restoreSavedThermalAndEc(verifyBatteryLimit: true)
        refreshAllTelemetry(recordPowerPoint: true)
    }

    private func seedDemoPowerHistory() {
        let now = Date()
        for offset in stride(from: 24, through: 1, by: -1) {
            let t = bridge.readThermalTelemetry()
            let b = bridge.readBatteryTelemetry()
            let c = bridge.makeDemoCpuLoadSnapshot()
            _ = powerEstimator.recordSample(
                thermal: t,
                battery: b,
                cpuSnapshot: c,
                isDemoMode: true,
                timestamp: now.addingTimeInterval(Double(-offset))
            )
        }
        refreshAllTelemetry(recordPowerPoint: true)
    }

    private func restoreSavedThermalAndEc(verifyBatteryLimit: Bool) {
        let savedRaw = defaults.string(forKey: PrefKeys.savedThermalProfile)
        if let savedRaw = savedRaw, let profile = ThermalProfilePreset(rawValue: savedRaw) {
            isAutoQuietActive = (profile == .autoQuiet)
            if profile == .autoQuiet {
                autoGovernor.resetToQuiet()
            }
            _ = bridge.applyThermalProfile(profile)
        } else {
            isAutoQuietActive = false
        }

        let savedEcRaw = Int32(defaults.integer(forKey: PrefKeys.savedEcFanMode))
        if let ecMode = EcFanMode(rawValue: savedEcRaw) {
            _ = bridge.setEcFanMode(ecMode)
        }

        if verifyBatteryLimit {
            let savedLimitRaw = defaults.integer(forKey: PrefKeys.savedBatteryLimit)
            if let preset = BatteryLimitPreset(rawValue: savedLimitRaw),
               preset != .limit100,
               battery.limitStopSoc != preset.rawValue {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard self?.mode == .manual else { return }
                    self?.bridge.applyBatteryLimitSilentlyIfPermitted(preset) {
                        self?.refreshAllTelemetry(recordPowerPoint: false)
                    }
                }
            }
        }
    }

    /// 唤醒后核查：若被内核 PreSleep 遗留压在 710MHz 或 EC 模式偏离则立即补拉
    private func verifyAndHealAfterWake(verifyBatteryLimit: Bool) {
        let t = bridge.readThermalTelemetry()
        let savedRaw = defaults.string(forKey: PrefKeys.savedThermalProfile)
        if let savedRaw = savedRaw, let profile = ThermalProfilePreset(rawValue: savedRaw) {
            if profile == .autoQuiet {
                if !autoGovernor.stage.matches(telemetry: t) {
                    _ = bridge.applyAutoStage(autoGovernor.stage)
                }
            } else if ThermalProfilePreset.match(telemetry: t) != profile {
                _ = bridge.applyThermalProfile(profile)
            }
        }
        if ecBoostOverlay == .none {
            let savedEcRaw = Int32(defaults.integer(forKey: PrefKeys.savedEcFanMode))
            if let ecMode = EcFanMode(rawValue: savedEcRaw), t.ecModeRaw >= 0, t.ecModeRaw != Int(ecMode.rawValue) {
                _ = bridge.setEcFanMode(ecMode)
            }
        }
        if verifyBatteryLimit {
            let savedLimitRaw = defaults.integer(forKey: PrefKeys.savedBatteryLimit)
            if let preset = BatteryLimitPreset(rawValue: savedLimitRaw), preset != .limit100 {
                battery = bridge.readBatteryTelemetry()
                if battery.limitStopSoc != preset.rawValue {
                    bridge.applyBatteryLimitSilentlyIfPermitted(preset) { [weak self] in
                        self?.refreshAllTelemetry(recordPowerPoint: false)
                    }
                }
            }
        }
        refreshAllTelemetry(recordPowerPoint: false)
    }

    // MARK: - 菜单栏点击、Popover 与独立悬浮窗管理

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(relativeTo: sender)
            return
        }
        let isRightClick = (event.type == .rightMouseUp) || event.modifierFlags.contains(.option)
        if isRightClick {
            if popover.isShown {
                popover.performClose(nil)
            }
            rebuildContextMenu()
            statusItem.menu = contextMenu
            sender.performClick(nil)
        } else {
            togglePopover(relativeTo: sender)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === contextMenu {
            statusItem.menu = nil
        }
    }

    private func togglePopover(relativeTo button: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
            updateUIVisibilityFlag()
        } else {
            store.isUIVisible = true
            pushStateToStore()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        updateUIVisibilityFlag()
    }

    private func openDetachedWindow() {
        if popover.isShown {
            popover.performClose(nil)
        }
        if let panel = detachedPanel {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            store.isDetachedWindowOpen = true
            updateUIVisibilityFlag()
            pushStateToStore()
            return
        }

        let hosting = NSHostingController(rootView: DashboardView(store: store))
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "Yoga Slim 7x · 实时监控 v1.5"
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentViewController = hosting
        panel.setContentSize(NSSize(width: 400, height: 660))
        panel.center()
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)

        detachedPanel = panel
        store.isDetachedWindowOpen = true
        updateUIVisibilityFlag()
        pushStateToStore()
    }

    private func closeDetachedWindow() {
        detachedPanel?.orderOut(nil)
        store.isDetachedWindowOpen = false
        updateUIVisibilityFlag()
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSPanel) === detachedPanel {
            store.isDetachedWindowOpen = false
            updateUIVisibilityFlag()
        }
    }

    private func updateUIVisibilityFlag() {
        let panelVisible = detachedPanel?.isVisible ?? false
        store.isUIVisible = popover.isShown || panelVisible
    }

    // MARK: - 右键精简快捷菜单

    private func rebuildContextMenu() {
        contextMenu.removeAllItems()

        let header = NSMenuItem(
            title: String(
                format: "Yoga Slim 7x v1.5 · CPU %.1fW · %d%% · %d RPM",
                cpuPower.totalWatts, battery.percent, max(0, thermal.ecFanRpm)
            ),
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        contextMenu.addItem(header)
        contextMenu.addItem(.separator())

        let winTitle = store.isDetachedWindowOpen ? "收回独立悬浮窗" : "打开独立悬浮窗（实时盯盘）"
        contextMenu.addItem(makeContextItem(title: winTitle, action: #selector(ctxToggleDetachedWindow)))

        if mode == .manual {
            let coolTitle = ecBoostOverlay == .manualQuickCool ? "⏹ 停止一键速冷" : "❄️ 一键速冷至静音停转"
            let coolItem = makeContextItem(title: coolTitle, action: #selector(ctxToggleQuickCool))
            coolItem.isEnabled = (thermal.ecModeRaw >= 0)
            contextMenu.addItem(coolItem)

            contextMenu.addItem(.separator())

            let matched = currentMatchedProfile()
            for (idx, profile) in ThermalProfilePreset.allCases.enumerated() {
                let item = makeContextItem(title: "模式：\(profile.shortTitle)", action: #selector(ctxSelectThermalProfile(_:)), tag: idx)
                item.state = (matched == profile) ? .on : .off
                contextMenu.addItem(item)
            }

            contextMenu.addItem(.separator())

            for preset in BatteryLimitPreset.allCases {
                let item = makeContextItem(title: "限充：\(preset.shortTitle)（\(preset.subtitle)）", action: #selector(ctxSelectBatteryPreset(_:)), tag: preset.rawValue)
                item.state = (battery.limitStopSoc == preset.rawValue) ? .on : .off
                contextMenu.addItem(item)
            }

            contextMenu.addItem(.separator())
        }
        contextMenu.addItem(makeContextItem(title: "复制诊断快照", action: #selector(ctxCopySnapshot)))
        contextMenu.addItem(makeContextItem(title: "退出控制台", action: #selector(ctxQuitApp), keyEquivalent: "q"))
    }

    private func makeContextItem(title: String, action: Selector, keyEquivalent: String = "", tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        item.tag = tag
        return item
    }

    @objc private func ctxToggleDetachedWindow() { handleToggleDetachedWindow() }
    @objc private func ctxToggleQuickCool() { handleToggleQuickCool() }
    @objc private func ctxCopySnapshot() { handleCopyDiagnosticSnapshot() }
    @objc private func ctxQuitApp() { handleQuitApp() }

    @objc private func ctxSelectThermalProfile(_ sender: NSMenuItem) {
        let all = ThermalProfilePreset.allCases
        guard sender.tag >= 0 && sender.tag < all.count else { return }
        handleSelectThermalProfile(all[sender.tag])
    }

    @objc private func ctxSelectBatteryPreset(_ sender: NSMenuItem) {
        guard let preset = BatteryLimitPreset(rawValue: sender.tag) else { return }
        handleSelectBatteryPreset(preset)
    }

    // MARK: - 1 秒节拍遥测采集、自适应调频与曲线记录

    private func handleOneSecondTick() {
        tickCounter += 1
        let snap = bridge.isDemoMode ? bridge.makeDemoCpuLoadSnapshot() : cpuSampler.sample()
        cpuSnapshot = snap

        // 每秒读取轻量的散热与频率 sysctl，确保 CPU 实时功率曲线具备真正的 1Hz 分辨率
        let latestThermal = bridge.readThermalTelemetry()
        thermal = latestThermal

        var didChangeControl = false
        if isAutoQuietActive {
            if let nextStage = autoGovernor.evaluate(
                cpu: snap,
                maxTempC: latestThermal.maxTempC,
                tsensValid: latestThermal.tsensValid
            ) {
                let errs = bridge.applyAutoStage(nextStage)
                lastErrorMessage = errs.isEmpty ? nil : "自适应切换异常: \(errs.joined(separator: ", "))"
                didChangeControl = true
            }
        }

        if mode == .manual && evaluateEcBoostOverlayOneSecond(latestThermal: latestThermal) {
            didChangeControl = true
        }

        // 每 2 秒或控制态变更时刷新一次 IOKit 电池字典；演示模式下每秒同步
        if didChangeControl || tickCounter % 2 == 0 || bridge.isDemoMode {
            battery = bridge.readBatteryTelemetry()
            if didChangeControl {
                thermal = bridge.readThermalTelemetry()
            }
            healCpuFreqIfNeeded()
        }

        updatePolicy()
        thermal.pld = bridge.nextPLD()
        // 1Hz 记录 CPU 实时功率样本入环形缓冲
        cpuPower = powerEstimator.recordSample(
            thermal: thermal,
            battery: battery,
            cpuSnapshot: cpuSnapshot,
            isDemoMode: bridge.isDemoMode
        )

        if capture != nil {
            thermal.counters = bridge.captureCounters()
            capture?.append(mode: mode, battery: battery, thermal: thermal, power: cpuPower)
            if capture?.remaining == 0 { finishCapture() }
        }
        updateStatusBarAppearance()
        if store.isUIVisible {
            pushStateToStore()
        }
    }

    /// 兜底纠偏：自动模式下校核实际频点与目标挡位一致；固定极静模式下避免醒后被内核 PreSleep 卡死在 710MHz
    private func healCpuFreqIfNeeded() {
        guard mode == .manual else { return }
        if isAutoQuietActive {
            if !autoGovernor.stage.matches(telemetry: thermal) {
                _ = bridge.applyAutoStage(autoGovernor.stage)
                thermal = bridge.readThermalTelemetry()
            }
        } else if defaults.string(forKey: PrefKeys.savedThermalProfile) == ThermalProfilePreset.quiet.rawValue,
                  thermal.cpufreqGov == 0 && thermal.cpufreqKhz <= 850000 {
            _ = bridge.setFixedCpuFreq(khz: 1670400)
            thermal = bridge.readThermalTelemetry()
        }
    }

    private func savedPolicyEcMode() -> EcFanMode {
        let raw = Int32(defaults.integer(forKey: PrefKeys.savedEcFanMode))
        return EcFanMode(rawValue: raw) ?? .quiet
    }

    private func cancelEcBoostOverlay(restoreHardware: Bool) {
        let wasActive = (ecBoostOverlay != .none)
        let targetMode = ecBoostRestoreMode
        ecBoostOverlay = .none
        ecBoostElapsedSec = 0
        ecBoostS0CoolSec = 0
        autoEcHotStreak = 0
        if wasActive && restoreHardware {
            _ = bridge.setEcFanMode(targetMode)
        }
    }

    /// 每秒推进一键速冷与高温自动联动 EC 增风状态机，若触发 EC 模式切换返回 true
    private func evaluateEcBoostOverlayOneSecond(latestThermal t: ThermalTelemetry) -> Bool {
        if autoEcCooldownSec > 0 {
            autoEcCooldownSec -= 1
        }

        switch ecBoostOverlay {
        case .manualQuickCool:
            ecBoostElapsedSec += 1
            let reachedCoolTarget = (t.ecTempC >= 0 && t.ecTempC <= 45)
            let alreadyStopped = (t.ecFanRpm == 0)
            let timedOut = (ecBoostElapsedSec >= manualQuickCoolMaxSec)
            if (ecBoostElapsedSec >= manualQuickCoolMinSec && (reachedCoolTarget || alreadyStopped)) || timedOut {
                cancelEcBoostOverlay(restoreHardware: true)
                return true
            }
            return false

        case .autoThermalAssist:
            ecBoostElapsedSec += 1
            if !isAutoQuietActive || !autoEcThermalAssistEnabled {
                cancelEcBoostOverlay(restoreHardware: true)
                return true
            }

            let isCoolIdle = (autoGovernor.stage == .s0Quiet) && (!t.tsensValid || t.maxTempC < 72.0)
            if isCoolIdle {
                ecBoostS0CoolSec += 1
            } else {
                ecBoostS0CoolSec = 0
            }

            if ecBoostElapsedSec >= 8 && isCoolIdle {
                let reachedQuietStop = (t.ecTempC >= 0 && t.ecTempC <= 46)
                let coolTimeCapHit = (ecBoostS0CoolSec >= autoEcAssistS0CoolMaxSec) && (!t.tsensValid || t.maxTempC < 65.0)
                if reachedQuietStop || coolTimeCapHit {
                    cancelEcBoostOverlay(restoreHardware: true)
                    autoEcCooldownSec = 20
                    return true
                }
            }
            return false

        case .none:
            guard isAutoQuietActive,
                  autoEcThermalAssistEnabled,
                  t.ecModeRaw >= 0,
                  savedPolicyEcMode() == .quiet,
                  EcFanMode(rawValue: Int32(t.ecModeRaw)) == .quiet else {
                autoEcHotStreak = 0
                return false
            }

            let isHot = (t.tsensValid && t.maxTempC >= 82.0 && autoGovernor.stage != .s0Quiet) || (t.ecTempC >= 58)
            let isUrgentHot = (t.tsensValid && t.maxTempC >= 86.0) || (t.ecTempC >= 60)
            if isHot && (autoEcCooldownSec == 0 || isUrgentHot) {
                autoEcHotStreak += 1
            } else {
                autoEcHotStreak = 0
            }

            if autoEcHotStreak >= 3 {
                ecBoostRestoreMode = .quiet
                ecBoostOverlay = .autoThermalAssist
                ecBoostElapsedSec = 0
                ecBoostS0CoolSec = 0
                autoEcHotStreak = 0
                if !bridge.setEcFanMode(.performance) {
                    ecBoostOverlay = .none
                    lastErrorMessage = "高温自动联动 EC 0x15 写入失败"
                }
                return true
            }
            return false
        }
    }

    private func refreshAllTelemetry(recordPowerPoint: Bool = false) {
        battery = bridge.readBatteryTelemetry()
        thermal = bridge.readThermalTelemetry()
        healCpuFreqIfNeeded()

        updatePolicy()
        if recordPowerPoint {
            thermal.pld = bridge.nextPLD()
            cpuPower = powerEstimator.recordSample(
                thermal: thermal,
                battery: battery,
                cpuSnapshot: cpuSnapshot,
                isDemoMode: bridge.isDemoMode
            )
        } else {
            cpuPower = powerEstimator.latestSnapshot
        }

        updateStatusBarAppearance()
        if store.isUIVisible {
            pushStateToStore()
        }
    }

    func selectYogaMode(_ newMode: YogaMode) {
        guard mode != newMode else { return }
        cancelPendingWakeVerify()
        cancelEcBoostOverlay(restoreHardware: true)
        isAutoQuietActive = false
        if mode == .smart {
            policy = bridge.applyBatteryGPU(false)
            if bridge.gpuNeedsRestore {
                pushStateToStore()
                return
            }
        }
        mode = newMode
        defaults.set(mode.rawValue, forKey: "yogaMode")
        lastSource = nil
        refreshAllTelemetry()
    }

    private func updatePolicy() {
        guard mode == .smart else {
            policy = mode == .manual ? "手动设置持续生效" : "不写入硬件"
            return
        }
        let dc = battery.powerSourceKnown && !battery.externalConnected
        guard lastSource != dc || (!dc && bridge.gpuNeedsRestore && tickCounter % 10 == 0) else { return }
        lastSource = dc
        policy = bridge.applyBatteryGPU(dc)
    }

    func capturePower(minutes: Int) {
        if capture != nil {
            finishCapture()
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Yoga-\(Int(Date().timeIntervalSince1970)).csv"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.captureURL = url
            self.capture = PowerCapture(minutes: minutes)
            self.pushStateToStore()
        }
    }

    private func finishCapture() {
        guard let recording = capture, let url = captureURL else { return }
        do {
            try (recording.rows.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            store.captureStatus = recording.summary
        } catch {
            lastErrorMessage = error.localizedDescription
            store.captureStatus = "CSV 保存失败"
        }
        capture = nil
        captureURL = nil
        store.recording = false
    }

    private func currentMatchedProfile() -> ThermalProfilePreset? {
        isAutoQuietActive ? .autoQuiet : ThermalProfilePreset.match(telemetry: thermal)
    }

    private func pushStateToStore() {
        store.mode = mode
        store.policy = policy
        store.recording = capture != nil
        if let capture = capture { store.captureStatus = "还需采集 \(capture.remaining) 个样本" }
        store.battery = battery
        store.thermal = thermal
        store.cpuSnapshot = cpuSnapshot
        store.cpuPower = cpuPower
        store.powerHistory = powerEstimator.samples(for: store.selectedWindow)
        store.powerStats = powerEstimator.stats(for: store.selectedWindow)
        store.isAutoQuietActive = isAutoQuietActive
        store.autoStage = autoGovernor.stage
        store.matchedProfile = currentMatchedProfile()
        store.ecBoostOverlay = ecBoostOverlay
        store.ecBoostElapsedSec = ecBoostElapsedSec
        store.ecBoostMaxSec = manualQuickCoolMaxSec
        store.autoEcThermalAssistEnabled = autoEcThermalAssistEnabled
        store.displayStyle = currentDisplayStyle
        store.autoRestoreOnLaunch = autoRestoreOnLaunch
        store.launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
        store.lastErrorMessage = lastErrorMessage
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem.button else { return }

        let symbolName: String
        if battery.isLimited && battery.shipLimitHeld {
            symbolName = "powerplug.fill"
        } else if battery.isCharging {
            symbolName = "battery.100percent.bolt"
        } else {
            symbolName = "battery.75percent"
        }
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "X1E 电源与散热状态") {
            image.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
        }

        let tempText = thermal.tsensValid ? String(format: "%.0f°C", thermal.maxTempC) : "--°C"
        let fanPrefix: String
        switch ecBoostOverlay {
        case .manualQuickCool: fanPrefix = "❄️"
        case .autoThermalAssist: fanPrefix = "⚡"
        case .none: fanPrefix = ""
        }
        let fanText = thermal.ecFanRpm >= 0 ? "\(fanPrefix)\(thermal.ecFanRpm)" : "--"
        let sysText = cpuPower.pld.map { String(format: "SYS %.1fW · ", $0.systemW) } ?? ""
        let cpuPowerText = String(format: "%.1fW", cpuPower.totalWatts)
        let currentSigned = formatSignedMa(battery.instantAmperageMa)
        let limitBadge = battery.isLimited ? "(\(battery.limitStopSoc)%)" : ""
        let autoBadge = isAutoQuietActive ? " | \(autoGovernor.stage.shortTag)" : ""
        let ecBoardTip = thermal.ecTempC >= 0 ? " | 板温 \(thermal.ecTempC)°C" : ""

        let titleText: String
        switch currentDisplayStyle {
        case .compact:
            titleText = " \(battery.percent)%\(limitBadge) · \(tempText) · \(fanText)"
        case .withCpuPower:
            titleText = " \(battery.percent)%\(limitBadge) · \(sysText)CPU \(cpuPowerText) · \(tempText) · \(fanText)"
        case .withCurrent:
            titleText = " \(battery.percent)%\(limitBadge) \(currentSigned) · \(tempText) · \(fanText)"
        case .minimal:
            let overlaySuffix = fanPrefix.isEmpty ? "" : " \(fanPrefix)"
            titleText = " \(battery.percent)%\(limitBadge)\(overlaySuffix)"
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        ]
        button.attributedTitle = NSAttributedString(string: titleText, attributes: attrs)
        button.toolTip = "电量 \(battery.percent)% | CPU \(cpuPowerText) (\(cpuPower.source.shortBadge)) | \(battery.stateLabel) \(currentSigned) | 限充 \(battery.limitStopSoc)% | SoC \(tempText)\(ecBoardTip) | 风扇 \(fanText) RPM\(autoBadge)\n左键打开仪表盘 · 右键快捷菜单"
    }

    // MARK: - DashboardActionDelegate 交互处理

    func handleSelectBatteryPreset(_ preset: BatteryLimitPreset) {
        lastErrorMessage = nil
        defaults.set(preset.rawValue, forKey: PrefKeys.savedBatteryLimit)
        store.isApplyingBatteryLimit = true

        bridge.applyBatteryLimit(preset) { [weak self] res in
            guard let self = self else { return }
            self.store.isApplyingBatteryLimit = false
            switch res {
            case .success:
                self.lastErrorMessage = nil
                self.refreshAllTelemetry(recordPowerPoint: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    self.refreshAllTelemetry(recordPowerPoint: false)
                }
            case .failure(let err):
                self.lastErrorMessage = err.localizedDescription
                self.refreshAllTelemetry(recordPowerPoint: false)
                self.showAlert(title: "设置充电上限失败", message: err.localizedDescription)
            }
        }
    }

    func handleSelectThermalProfile(_ profile: ThermalProfilePreset) {
        cancelPendingWakeVerify()
        cancelEcBoostOverlay(restoreHardware: false)
        defaults.set(profile.rawValue, forKey: PrefKeys.savedThermalProfile)
        defaults.set(Int(profile.pairedEcMode.rawValue), forKey: PrefKeys.savedEcFanMode)

        if profile == .autoQuiet {
            isAutoQuietActive = true
            autoGovernor.resetToQuiet()
            cpuSampler.reset()
        } else {
            isAutoQuietActive = false
        }

        let errs = bridge.applyThermalProfile(profile)
        lastErrorMessage = errs.isEmpty ? nil : "部分参数写入失败: \(errs.joined(separator: ", "))"
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleSelectEcFanMode(_ mode: EcFanMode) {
        cancelEcBoostOverlay(restoreHardware: false)
        defaults.set(Int(mode.rawValue), forKey: PrefKeys.savedEcFanMode)
        let ok = bridge.setEcFanMode(mode)
        lastErrorMessage = ok ? nil : "EC 固件档位 \(mode.hexLabel) 写入失败"
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleToggleQuickCool() {
        if ecBoostOverlay == .manualQuickCool {
            cancelEcBoostOverlay(restoreHardware: true)
            lastErrorMessage = nil
            refreshAllTelemetry(recordPowerPoint: false)
            return
        }

        let t = bridge.readThermalTelemetry()
        guard t.ecModeRaw >= 0 else {
            lastErrorMessage = "当前内核未接入 EC 温控切换接口"
            refreshAllTelemetry(recordPowerPoint: false)
            return
        }
        if t.ecFanRpm == 0 && t.ecTempC >= 0 && t.ecTempC <= 45 && EcFanMode(rawValue: Int32(t.ecModeRaw)) == .quiet {
            lastErrorMessage = nil
            refreshAllTelemetry(recordPowerPoint: false)
            return
        }

        let restoreTarget = (ecBoostOverlay == .autoThermalAssist) ? ecBoostRestoreMode : savedPolicyEcMode()
        ecBoostRestoreMode = (restoreTarget == .performance) ? .quiet : restoreTarget
        ecBoostOverlay = .manualQuickCool
        ecBoostElapsedSec = 0
        ecBoostS0CoolSec = 0
        autoEcHotStreak = 0

        let ok = bridge.setEcFanMode(.performance)
        if !ok {
            ecBoostOverlay = .none
            lastErrorMessage = "启动速冷失败：写入 EC 0x15 失败"
        } else {
            lastErrorMessage = nil
        }
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleToggleAutoEcAssist() {
        autoEcThermalAssistEnabled.toggle()
        if !autoEcThermalAssistEnabled && ecBoostOverlay == .autoThermalAssist {
            cancelEcBoostOverlay(restoreHardware: true)
        }
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleToggleGpuSlumber() {
        let next: Int32 = (thermal.gpuSlumberMode > 0) ? 0 : 1
        applySingleSysctl("debug.x1e_gpu_slumber", value: next)
    }

    func handleToggleInputBoostOff() {
        yieldAutoControlToManual()
        let next: Int32 = (thermal.inputBoost == 0) ? 1 : 0
        applySingleSysctl("debug.x1e_input_boost", value: next)
    }

    func handleToggleDdrFloorOff() {
        yieldAutoControlToManual()
        let next: Int32 = (thermal.ddrBwFloor == 0) ? 1 : 0
        applySingleSysctl("debug.x1e_ddr_bw_floor", value: next)
    }

    func handleSelectCpuMode(tag: Int) {
        yieldAutoControlToManual()
        let ok: Bool
        if tag < 0 {
            ok = bridge.setSysctlInt("debug.x1e_cpufreq_gov", value: Int32(-tag))
        } else {
            ok = bridge.setFixedCpuFreq(khz: Int32(tag))
        }
        if ok && mode == .smart {
            lastSource = nil
            defaults.set("manual", forKey: PrefKeys.savedThermalProfile)
        }
        lastErrorMessage = ok ? nil : "CPU 调频写入失败"
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleSelectThermalLimitC(_ tempC: Int) {
        yieldAutoControlToManual()
        applySingleSysctl("debug.x1e_thermal_limit_c", value: Int32(tempC))
    }

    func handleSelectDisplayStyle(_ style: StatusBarDisplayStyle) {
        currentDisplayStyle = style
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleToggleAutoRestore() {
        autoRestoreOnLaunch.toggle()
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleToggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "自启设置失败: \(error.localizedDescription)"
            showAlert(title: "开机自启切换失败", message: error.localizedDescription)
        }
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleToggleDetachedWindow() {
        if store.isDetachedWindowOpen {
            closeDetachedWindow()
        } else {
            openDetachedWindow()
        }
    }

    func handleCopyDiagnosticSnapshot() {
        refreshAllTelemetry(recordPowerPoint: false)
        let autoDesc = isAutoQuietActive ? "开启 (\(autoGovernor.stage.rawValue))" : "关闭（手动模式）"
        let assistDesc: String
        switch ecBoostOverlay {
        case .manualQuickCool:
            assistDesc = "一键速冷中 (已吹 \(ecBoostElapsedSec)s / 回切 \(ecBoostRestoreMode.hexLabel))"
        case .autoThermalAssist:
            assistDesc = "高温自动联动 0x15 排热中 (已吹 \(ecBoostElapsedSec)s / S0吹冷 \(ecBoostS0CoolSec)s)"
        case .none:
            assistDesc = autoEcThermalAssistEnabled ? "高温自动联动=开（待命）" : "高温自动联动=关"
        }
        let stats = powerEstimator.stats(for: store.selectedWindow)
        let text = bridge.buildDiagnosticSnapshot(
            battery: battery,
            thermal: thermal,
            power: cpuPower,
            powerStats: stats,
            autoModeNote: autoDesc,
            ecAssistNote: assistDesc,
            cpuSnapshot: cpuSnapshot
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        store.showCopiedFeedback()
    }

    func handleManualRefresh() {
        refreshAllTelemetry(recordPowerPoint: false)
    }

    func handleClearError() {
        lastErrorMessage = nil
        store.lastErrorMessage = nil
    }

    func handleQuitApp() {
        NSApp.terminate(nil)
    }

    private func yieldAutoControlToManual() {
        cancelPendingWakeVerify()
        if isAutoQuietActive {
            isAutoQuietActive = false
            defaults.set("manual", forKey: PrefKeys.savedThermalProfile)
        }
    }

    private func applySingleSysctl(_ key: String, value: Int32) {
        let ok = bridge.setSysctlInt(key, value: value)
        lastErrorMessage = ok ? nil : "写入 \(key)=\(value) 失败"
        refreshAllTelemetry(recordPowerPoint: false)
    }

    // MARK: - 格式化与系统弹窗

    private func formatSignedMa(_ ma: Int) -> String {
        if ma > 0 { return "+\(ma) mA" }
        if ma < 0 { return "\(ma) mA" }
        return "0 mA"
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
