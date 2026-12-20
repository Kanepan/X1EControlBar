import Foundation

// MARK: - 电池遥测数据结构

/// 来自 IOKit AppleSmartBattery 与内核 sysctl 的实时电池及限充状态
struct BatteryTelemetry {
    var percent: Int = 0
    var currentCapMah: Int = 0
    var maxCapMah: Int = 0
    var designCapMah: Int = 0
    var cycleCount: Int = 0
    var voltageMv: Int = 0
    var instantAmperageMa: Int = 0
    var averageCurrentMa: Int = 0
    var batteryTempC: Double = 0
    var powerSourceKnown = false
    var externalConnected: Bool = false
    var isCharging: Bool = false
    var fullyCharged: Bool = false
    var adapterWatts: Int = 0
    var adapterName: String = ""

    /// 内核 debug.x1e_batt_limit 拆解后的停充/回充阈值（默认 100/95）
    var limitStopSoc: Int = 100
    var limitResumeSoc: Int = 95

    /// AppleSmartBattery::ShipChargeLimitData 中的固件握手状态
    var shipLimitSupported: Bool = false
    var shipLimitEnabled: Bool = false
    var shipLimitHeld: Bool = false
    var shipLimitPending: Bool = false
    var shipLimitUiSoc: Int = 0

    /// 实时充放功率（单位 W，正值充电、负值放电）
    var powerWatts: Double {
        (Double(voltageMv) * Double(instantAmperageMa)) / 1_000_000.0
    }

    /// 离电时的整机实测放电功耗（仅在未接电源且有放电电流时有效，单位 W）
    var dischargeSystemWatts: Double? {
        guard !externalConnected, powerWatts < -0.05 else { return nil }
        return abs(powerWatts)
    }

    /// 电池健康度百分比（满充容量 / 设计容量）
    var healthPercent: Int {
        guard designCapMah > 0 else { return 100 }
        return Int((Double(maxCapMah) * 100.0 / Double(designCapMah)).rounded())
    }

    /// 是否处于限充模式（停充阈值 < 100）
    var isLimited: Bool {
        limitStopSoc < 100
    }

    /// 人类可读的当前充放电状态描述
    var stateLabel: String {
        if !externalConnected {
            return "电池供电中"
        }
        if isLimited && shipLimitHeld {
            return "已达上限·旁路停充"
        }
        if isCharging {
            return "充电中"
        }
        if fullyCharged || percent >= 99 {
            return "已充满"
        }
        return "外接电源待机"
    }

    /// PMIC 限充握手状态说明
    var limitSyncLabel: String {
        guard isLimited else { return "未限充（默认 100%）" }
        if shipLimitPending {
            return "等待 PMIC 确认…"
        } else if shipLimitHeld {
            return "PMIC 旁路停充中"
        } else if shipLimitEnabled {
            return "限充策略已生效"
        } else {
            return "正在下发硬件…"
        }
    }
}

// MARK: - 散热与 CPU/GPU 遥测数据结构

/// 来自内核 debug.x1e_* sysctl 的实时温度、EC 风扇和频点状态
struct ThermalTelemetry {
    var ecFanRpm: Int = -1
    var ecTempC: Int = -1
    var ecModeRaw: Int = -1

    // 温度（°C）
    var maxTempC: Double = 0
    var c0TempC: Double = 0
    var c1TempC: Double = 0
    var c2TempC: Double = 0
    var gpuTempC: Double = 0
    var nspTempC: Double = 0
    var thermalThrottleState: Int = 0
    var tsensValid: Bool = false

    // CPU 三簇频率（MHz）与 1s 利用率
    var c0Mhz: Int = 0
    var c0UtilPct: Int = 0
    var c1Mhz: Int = 0
    var c1UtilPct: Int = 0
    var c2Mhz: Int = 0
    var c2UtilPct: Int = 0

    // GPU 与 Slumber 状态
    var gpuCurMhz: Int = 0
    var gpuSlumberMode: Int = 0
    var gpuSlumbering: Bool = false
    var gpuGxPowered: Bool = true
    var gpuSlumberEntries: UInt64 = 0

    // 可写调频参数当前值
    var cpufreqGov: Int = 3
    var cpufreqKhz: Int = 3417600
    var inputBoost: Int = 1
    var ddrBwFloor: Int = 1
    var thermalLimitC: Int = 95
    var gpuAnimOpp: Int = 10
    var gpuComputeBoost: Int = 11
    var gpuDcvsSwapOpp: Int = 6
    var gpuDcvsTarget: Int = 50
    var gpuOppLock: Int = 0

    var pld: PLDSample?
    var idle = IdleStatus()
    var memoryRequests = ""
    var counters = [String](repeating: "", count: 5)
    var hardwareCpuPowerMw: Int? = nil
}

// MARK: - CPU 实时功率与历史曲线数据结构

/// CPU 功率读数来源标识（诚实标明实测或估算）
enum CpuPowerSource: String {
    case hardwareSysctl = "硬件实测"
    case x1ePhysicsModel = "X1E 模型估算"
    case demoSimulated = "演示模式"

    var shortBadge: String {
        switch self {
        case .hardwareSysctl: return "硬件实测"
        case .x1ePhysicsModel: return "X1E 估算"
        case .demoSimulated: return "演示数据"
        }
    }
}

/// 单帧 CPU 实时功率分解结果
struct CpuPowerSnapshot {
    var totalWatts: Double = 0
    var dynamicWatts: Double = 0
    var staticWatts: Double = 0
    var clusterWatts: [Double] = [0, 0, 0]
    var pld: PLDSample?
    var batterySystemWatts: Double? = nil
    var source: CpuPowerSource = .x1ePhysicsModel
    var batteryClamped: Bool = false
}

/// 曲线历史单点样本（1Hz 采样）
struct PowerHistorySample: Identifiable {
    let id: UInt64
    let timestamp: Date
    let cpuWatts: Double
    let batterySystemWatts: Double?
    let socTempC: Double
    let avgBusyPct: Double
    let ecFanRpm: Int
}

/// 实时功率曲线展示的时间窗口
enum PowerHistoryWindow: Int, CaseIterable, Identifiable {
    case oneMinute = 60
    case fiveMinutes = 300
    case thirtyMinutes = 1800

    var id: Int { rawValue }

    var shortTitle: String {
        switch self {
        case .oneMinute: return "1分钟"
        case .fiveMinutes: return "5分钟"
        case .thirtyMinutes: return "30分钟"
        }
    }
}

/// 当前时间窗口内的统计摘要
struct PowerWindowStats {
    var currentWatts: Double = 0
    var averageWatts: Double = 0
    var peakWatts: Double = 0
    var minWatts: Double = 0
    var sampleCount: Int = 0
}

// MARK: - 电池限充预设档位

enum BatteryLimitPreset: Int, CaseIterable, Identifiable {
    case limit65 = 65
    case limit85 = 85
    case limit95 = 95
    case limit100 = 100

    var id: Int { rawValue }

    /// 传给 /usr/local/bin/x1e-battery-set 的真实命令行参数（100% 必须传 0）
    var cliArgument: String {
        switch self {
        case .limit65: return "65"
        case .limit85: return "85"
        case .limit95: return "95"
        case .limit100: return "0"
        }
    }

    var resumeSoc: Int {
        switch self {
        case .limit65: return 60
        case .limit85: return 80
        case .limit95: return 90
        case .limit100: return 95
        }
    }

    var shortTitle: String {
        "\(rawValue)%"
    }

    var subtitle: String {
        switch self {
        case .limit65: return "长期插电"
        case .limit85: return "均衡养护"
        case .limit95: return "近满外带"
        case .limit100: return "不限充"
        }
    }

    var displayTitle: String {
        switch self {
        case .limit65: return "停充 65%（回充 60% · 长期插电养护）"
        case .limit85: return "停充 85%（回充 80% · 兼顾续航寿命）"
        case .limit95: return "停充 95%（回充 90% · 近满电外带）"
        case .limit100: return "停充 100%（不限充 · 恢复默认）"
        }
    }
}

// MARK: - 散热静音预设档位

enum ThermalProfilePreset: String, CaseIterable, Identifiable {
    case autoQuiet = "autoQuiet"
    case quiet = "quiet"
    case balanced = "balanced"
    case stock = "stock"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .autoQuiet: return "旧版三档"
        case .quiet: return "极静办公"
        case .balanced: return "均衡省电"
        case .stock: return "原厂默认"
        }
    }

    var cardSubtitle: String {
        switch self {
        case .autoQuiet: return "1.67G ⇄ 3.42G + 协同温控"
        case .quiet: return "定频 1.67GHz · quiet55"
        case .balanced: return "动态调度 · 均衡曲线"
        case .stock: return "全速释放 · 性能曲线"
        }
    }

    var symbolName: String {
        switch self {
        case .autoQuiet: return "sparkles"
        case .quiet: return "leaf.fill"
        case .balanced: return "dial.medium.fill"
        case .stock: return "flame.fill"
        }
    }

    var displayTitle: String {
        switch self {
        case .autoQuiet: return "旧版三档（自动静音 1.67G ⇄ 爆发 3.42G + 协同温控）"
        case .quiet: return "极静办公（定频 1.67GHz + EC quiet55 静音档）"
        case .balanced: return "均衡省电（敏捷调度 + EC 原厂均衡档）"
        case .stock: return "原厂默认（恢复开机全速 + EC 原厂性能档）"
        }
    }

    var pairedEcMode: EcFanMode {
        switch self {
        case .autoQuiet, .quiet: return .quiet
        case .balanced: return .balanced
        case .stock: return .performance
        }
    }

    /// 匹配当前系统调频参数是否吻合该预设（不强绑实验开关 gpu_slumber）
    static func match(telemetry t: ThermalTelemetry) -> ThermalProfilePreset? {
        if t.cpufreqGov == 0 &&
           abs(t.cpufreqKhz - 1670400) < 20000 &&
           t.inputBoost == 0 &&
           t.ddrBwFloor == 0 &&
           t.gpuAnimOpp == 0 &&
           t.gpuComputeBoost == 0 &&
           t.gpuDcvsSwapOpp == 3 &&
           t.gpuDcvsTarget == 75 &&
           t.thermalLimitC == 80 &&
           t.gpuOppLock == 0 {
            return .quiet
        }
        if t.cpufreqGov == 3 &&
           t.inputBoost == 0 &&
           t.ddrBwFloor == 0 &&
           t.gpuAnimOpp == 6 &&
           t.gpuComputeBoost == 8 &&
           t.gpuDcvsSwapOpp == 4 &&
           t.gpuDcvsTarget == 65 &&
           t.thermalLimitC == 85 &&
           t.gpuOppLock == 0 {
            return .balanced
        }
        if t.cpufreqGov == 3 &&
           t.inputBoost == 1 &&
           t.ddrBwFloor == 1 &&
           t.gpuAnimOpp == 10 &&
           t.gpuComputeBoost == 11 &&
           t.gpuDcvsSwapOpp == 6 &&
           t.gpuDcvsTarget == 50 &&
           t.thermalLimitC == 95 &&
           t.gpuOppLock == 0 {
            return .stock
        }
        return nil
    }
}

// MARK: - EC 固件温控档位（IT8987 I2C5 0x76 reg 0x82，适配 EC63-v3-quiet55）

enum EcFanMode: Int32, CaseIterable, Identifiable {
    case quiet = 17       // 0x11: quiet55 5 档零噪曲线（>=55°C 起转 1900/1700，<=46°C 停转）
    case balanced = 19    // 0x13: 原厂 7 档均衡曲线（>=43°C 起转）
    case performance = 21 // 0x15: 原厂 9 档全速曲线（强力散热兜底）

    var id: Int32 { rawValue }

    var hexLabel: String {
        String(format: "0x%02X", rawValue)
    }

    var shortLabel: String {
        switch self {
        case .quiet: return "静音 \(hexLabel)"
        case .balanced: return "均衡 \(hexLabel)"
        case .performance: return "性能 \(hexLabel)"
        }
    }

    var displayTitle: String {
        switch self {
        case .quiet: return "EC 静音曲线 (\(hexLabel) · quiet55: ≥55°C起转 / ≤46°C停转)"
        case .balanced: return "EC 均衡曲线 (\(hexLabel) · 原厂7档 · ≥43°C起转)"
        case .performance: return "EC 原厂性能 (\(hexLabel) · 原厂9档 · 强力散热兜底)"
        }
    }

    /// 根据当前模式与转速生成精准的人类可读状态说明（适配 EC63-quiet55 5 档实测转速）
    static func fanLevelSummary(mode: EcFanMode?, rpm: Int, ecTempC: Int) -> String {
        if rpm == 0 {
            if mode == .quiet, ecTempC >= 0 {
                let margin = 55 - ecTempC
                let marginText = margin > 0 ? "距起转 +\(margin)°C" : "临近 55°C 起转"
                return "零噪停转 · \(marginText)"
            }
            return "零噪停转"
        }

        if mode == .quiet {
            let stage: String
            switch rpm {
            case ..<2250: stage = "lv1 柔和微风"
            case ..<3100: stage = "lv2 轻风散热"
            case ..<4200: stage = "lv3 主动强风"
            default: stage = "lv4 兜底全速"
            }
            return "\(stage) · ≤46°C停转"
        }

        let modeDesc = mode?.shortLabel ?? "EC"
        let speedHint = rpm >= 3200 ? "强力排热" : "主动吹风"
        return "\(speedHint) · \(modeDesc)"
    }
}

// MARK: - EC 临时增风协同覆盖状态（一键速冷 / 高温自动联动）

enum EcBoostOverlayKind: Equatable {
    case none
    case manualQuickCool      // 用户手动触发「一键速冷至静音停转」
    case autoThermalAssist    // autoQuiet 高温自动借调 0x15 压温，降温后自动回 0x11
}

// MARK: - 菜单栏展示样式

enum StatusBarDisplayStyle: String, CaseIterable, Identifiable {
    case compact = "compact"
    case withCpuPower = "withCpuPower"
    case withCurrent = "withCurrent"
    case minimal = "minimal"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .compact: return "标准"
        case .withCpuPower: return "整机与 CPU"
        case .withCurrent: return "详细电流"
        case .minimal: return "极简"
        }
    }

    var displayTitle: String {
        switch self {
        case .compact: return "标准（电量 · 温度 · 风扇转速）"
        case .withCpuPower: return "含功率（电量 · 整机与 CPU 功率 · 温度 · 风扇）"
        case .withCurrent: return "详细（电量 · 电流mA · 温度 · 风扇转速）"
        case .minimal: return "极简（仅电量与限充标记）"
        }
    }
}
