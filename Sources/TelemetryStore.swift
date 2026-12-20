import Combine
import Foundation

/// SwiftUI 仪表盘操作回调协议（与 AppController 解耦）
protocol DashboardActionDelegate: AnyObject {
    func selectYogaMode(_ mode: YogaMode)
    func capturePower(minutes: Int)
    func handleSelectBatteryPreset(_ preset: BatteryLimitPreset)
    func handleSelectThermalProfile(_ profile: ThermalProfilePreset)
    func handleSelectEcFanMode(_ mode: EcFanMode)
    func handleToggleQuickCool()
    func handleToggleAutoEcAssist()
    func handleToggleGpuSlumber()
    func handleToggleInputBoostOff()
    func handleToggleDdrFloorOff()
    func handleSelectCpuMode(tag: Int)
    func handleSelectThermalLimitC(_ tempC: Int)
    func handleSelectDisplayStyle(_ style: StatusBarDisplayStyle)
    func handleToggleAutoRestore()
    func handleToggleLaunchAtLogin()
    func handleToggleDetachedWindow()
    func handleCopyDiagnosticSnapshot()
    func handleManualRefresh()
    func handleClearError()
    func handleQuitApp()
}

/// 面向 SwiftUI 仪表盘的响应式状态仓库
/// 仅在 Popover 或独立悬浮窗可见时推送更新，避免后台空闲时触发多余界面重绘
final class TelemetryStore: ObservableObject {
    weak var actionDelegate: DashboardActionDelegate?

    /// 界面可见性标志（Popover 打开或悬浮窗可见时为 true）
    var isUIVisible: Bool = false

    @Published var mode = YogaMode.smart
    @Published var policy = ""
    @Published var captureStatus = ""
    @Published var recording = false
    @Published var battery = BatteryTelemetry()
    @Published var thermal = ThermalTelemetry()
    @Published var cpuSnapshot = CpuLoadSnapshot()
    @Published var cpuPower = CpuPowerSnapshot()
    @Published var powerHistory: [PowerHistorySample] = []
    @Published var powerStats = PowerWindowStats()

    // 图表交互偏好（仅前端展示状态）
    @Published var selectedWindow: PowerHistoryWindow = .oneMinute
    @Published var showBatterySystemOverlay: Bool = true

    // 控制策略状态
    @Published var isAutoQuietActive: Bool = true
    @Published var autoStage: AutoPerfStage = .s0Quiet
    @Published var matchedProfile: ThermalProfilePreset? = .autoQuiet
    @Published var ecBoostOverlay: EcBoostOverlayKind = .none
    @Published var ecBoostElapsedSec: Int = 0
    @Published var ecBoostMaxSec: Int = 60
    @Published var autoEcThermalAssistEnabled: Bool = true

    // 偏好与界面反馈
    @Published var displayStyle: StatusBarDisplayStyle = .withCpuPower
    @Published var autoRestoreOnLaunch: Bool = true
    @Published var launchAtLoginEnabled: Bool = false
    @Published var isDetachedWindowOpen: Bool = false
    @Published var isApplyingBatteryLimit: Bool = false
    @Published var lastErrorMessage: String? = nil
    @Published var copiedToastVisible: Bool = false
    @Published var isDemoMode: Bool = false

    /// 供切换窗口时长时立即重新切分历史序列与统计值
    var historyProvider: ((PowerHistoryWindow) -> ([PowerHistorySample], PowerWindowStats))?

    func selectWindow(_ window: PowerHistoryWindow) {
        selectedWindow = window
        if let provider = historyProvider {
            let (samples, stats) = provider(window)
            powerHistory = samples
            powerStats = stats
        }
    }

    func showCopiedFeedback() {
        copiedToastVisible = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.copiedToastVisible = false
        }
    }
}
