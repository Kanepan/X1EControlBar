import Foundation

/// CPU 实时功率采集与物理估算引擎（硬件直出优先 + X1E-78-100 动态/漏电模型 + 环形历史缓冲）
final class CpuPowerEstimator {
    /// 历史样本最大容量（30 分钟 @ 1Hz）
    static let maxHistoryCount: Int = 1800

    /// Qualcomm Snapdragon X1E-78-100（13 档 OPP）分段归一化电压表 (MHz, V_norm)
    private static let oppVoltageTable: [(mhz: Double, vNorm: Double)] = [
        (710.4,  0.58),
        (998.4,  0.63),
        (1440.0, 0.69),
        (1670.4, 0.72),
        (1920.0, 0.76),
        (2188.8, 0.81),
        (2515.2, 0.86),
        (2707.2, 0.90),
        (2976.0, 0.95),
        (3206.4, 1.00),
        (3417.6, 1.04)
    ]

    /// 参考最高频率（MHz）
    private static let refMaxMhz: Double = 3417.6
    /// 单簇（4 核 Oryon）在参考点下的动态功率系数（W）
    private static let clusterDynamicCoeffW: Double = 10.6
    /// 活跃簇的二级缓存/总线唤醒底噪系数（W）
    private static let clusterActiveOverheadW: Double = 0.28
    /// 38°C 基准静态漏电（W）与温度指数系数
    private static let baseStaticWatts: Double = 0.42
    private static let leakageTempAlpha: Double = 0.022
    /// 离电时非 CPU 整机基底（OLED + 内存 + 主板）保守下限（W）
    private static let nonCpuSystemFloorW: Double = 1.2
    /// 指数移动平均平滑系数（兼顾响应灵敏度与视觉平滑）
    private static let emaAlpha: Double = 0.60

    private var smoothedTotalW: Double?
    private var smoothedClusterW: [Double] = [0, 0, 0]
    private var nextSampleId: UInt64 = 1
    private(set) var history: [PowerHistorySample] = []
    private(set) var latestSnapshot = CpuPowerSnapshot()

    func resetSmoothing() {
        smoothedTotalW = nil
        smoothedClusterW = [0, 0, 0]
    }

    func clearHistory() {
        history.removeAll(keepingCapacity: true)
        resetSmoothing()
    }

    /// 评估当前帧 CPU 实时功率并写入 1Hz 环形历史缓冲
    @discardableResult
    func recordSample(
        thermal: ThermalTelemetry,
        battery: BatteryTelemetry,
        cpuSnapshot: CpuLoadSnapshot,
        isDemoMode: Bool = false,
        timestamp: Date = Date()
    ) -> CpuPowerSnapshot {
        let snapshot = estimate(
            thermal: thermal,
            battery: battery,
            cpuSnapshot: cpuSnapshot,
            isDemoMode: isDemoMode
        )
        latestSnapshot = snapshot

        let sample = PowerHistorySample(
            id: nextSampleId,
            timestamp: timestamp,
            cpuWatts: snapshot.totalWatts,
            batterySystemWatts: snapshot.batterySystemWatts,
            socTempC: thermal.tsensValid ? thermal.maxTempC : max(0, Double(thermal.ecTempC)),
            avgBusyPct: cpuSnapshot.valid ? cpuSnapshot.avgBusyPct : 0,
            ecFanRpm: max(0, thermal.ecFanRpm)
        )
        nextSampleId &+= 1

        history.append(sample)
        if history.count > Self.maxHistoryCount {
            history.removeFirst(history.count - Self.maxHistoryCount)
        }
        return snapshot
    }

    /// 纯计算单帧 CPU 实时功率（供实时采样与单元测试复用）
    func estimate(
        thermal: ThermalTelemetry,
        battery: BatteryTelemetry,
        cpuSnapshot: CpuLoadSnapshot,
        isDemoMode: Bool = false
    ) -> CpuPowerSnapshot {
        let sysDischargeW = thermal.pld?.systemW ?? battery.dischargeSystemWatts
        if let pld = thermal.pld, let clusters = pld.clusterW {
            return CpuPowerSnapshot(totalWatts: clusters.reduce(0, +), clusterWatts: clusters,
                                    pld: pld, batterySystemWatts: pld.systemW, source: .hardwareSysctl)
        }

        // 1. 最高优先级：如果内核暴露了硬件实测 CPU 功率 sysctl（mW）且有效，直接使用
        if let hwMw = thermal.hardwareCpuPowerMw, hwMw > 0 {
            let rawW = Double(hwMw) / 1000.0
            let totalW = applyEma(rawTotal: rawW, rawClusters: distributeByLoad(totalW: rawW, thermal: thermal, cpuSnapshot: cpuSnapshot))
            return CpuPowerSnapshot(
                totalWatts: totalW.total,
                dynamicWatts: max(0, totalW.total - Self.baseStaticWatts),
                staticWatts: min(totalW.total, Self.baseStaticWatts),
                clusterWatts: totalW.clusters,
                pld: thermal.pld, batterySystemWatts: sysDischargeW,
                source: isDemoMode ? .demoSimulated : .hardwareSysctl,
                batteryClamped: false
            )
        }

        // 2. X1E-78-100 物理电压-频率-忙率 + 温度漏电估算模型
        let fallbackMhz = max(710, thermal.cpufreqKhz / 1000)
        let clusterMhz: [Double] = [
            Double(thermal.c0Mhz > 0 ? thermal.c0Mhz : fallbackMhz),
            Double(thermal.c1Mhz > 0 ? thermal.c1Mhz : fallbackMhz),
            Double(thermal.c2Mhz > 0 ? thermal.c2Mhz : fallbackMhz)
        ]

        // 当处于固定频率模式（gov=0）时内核 cluster 利用率不刷新，优先采用 host_processor_info 真实逐簇忙率
        let clusterUtil: [Double]
        if cpuSnapshot.valid {
            clusterUtil = (0..<3).map { idx in
                let raw = (thermal.cpufreqGov == 0)
                    ? Double(cpuSnapshot.clusterUtilPct[idx])
                    : Double(max(cpuSnapshot.clusterUtilPct[idx], kernelClusterUtil(thermal, idx)))
                return min(100.0, max(0.0, raw)) / 100.0
            }
        } else {
            clusterUtil = [
                Double(min(100, max(0, thermal.c0UtilPct))) / 100.0,
                Double(min(100, max(0, thermal.c1UtilPct))) / 100.0,
                Double(min(100, max(0, thermal.c2UtilPct))) / 100.0
            ]
        }

        // 静态温度漏电项（随 TSENS SoC 温度指数微升）
        let refTempC = thermal.tsensValid ? thermal.maxTempC : (thermal.ecTempC > 0 ? Double(thermal.ecTempC) + 8.0 : 42.0)
        let deltaT = max(0.0, min(65.0, refTempC - 38.0))
        let staticW = Self.baseStaticWatts * exp(Self.leakageTempAlpha * deltaT)

        var rawClusterW = [0.0, 0.0, 0.0]
        var rawDynamicW = 0.0
        for i in 0..<3 {
            let fMhz = clusterMhz[i]
            let u = clusterUtil[i]
            let vNorm = Self.normalizedVoltage(forMhz: fMhz)
            let vfScale = vNorm * vNorm * (fMhz / Self.refMaxMhz)
            let activeOverhead = (u > 0.01) ? (Self.clusterActiveOverheadW * vfScale * min(1.0, u * 4.0)) : 0.0
            let dyn = Self.clusterDynamicCoeffW * vfScale * u + activeOverhead
            rawClusterW[i] = dyn
            rawDynamicW += dyn
        }

        var rawTotalW = rawDynamicW + staticW
        var clamped = false

        // 3. 离电物理上界校验：电池实测整机功耗作为合理约束，避免模型高估突破整机真实放电功率
        if let sysW = sysDischargeW, sysW > 1.5 {
            let maxPlausibleCpuW = max(0.35, sysW - Self.nonCpuSystemFloorW)
            if rawTotalW > maxPlausibleCpuW {
                let ratio = maxPlausibleCpuW / max(0.01, rawTotalW)
                rawTotalW = maxPlausibleCpuW
                rawDynamicW *= ratio
                rawClusterW = rawClusterW.map { $0 * ratio }
                clamped = true
            }
        }

        // 静态漏电均摊至三簇用于展示分解，使 sum(clusterWatts) == totalWatts
        let perClusterStatic = (rawTotalW - rawDynamicW) / 3.0
        let totalPerCluster = rawClusterW.map { $0 + perClusterStatic }

        let smoothed = applyEma(rawTotal: rawTotalW, rawClusters: totalPerCluster)
        let finalStatic = min(smoothed.total, rawTotalW - rawDynamicW)

        return CpuPowerSnapshot(
            totalWatts: smoothed.total,
            dynamicWatts: max(0.0, smoothed.total - finalStatic),
            staticWatts: max(0.0, finalStatic),
            clusterWatts: smoothed.clusters,
            pld: thermal.pld, batterySystemWatts: sysDischargeW,
            source: isDemoMode ? .demoSimulated : .x1ePhysicsModel,
            batteryClamped: clamped
        )
    }

    /// 返回指定时间窗口内的历史样本切片
    func samples(for window: PowerHistoryWindow) -> [PowerHistorySample] {
        let count = window.rawValue
        if history.count <= count {
            return history
        }
        return Array(history.suffix(count))
    }

    /// 计算指定时间窗口内的功率统计指标（当前 / 均值 / 峰值 / 谷值）
    func stats(for window: PowerHistoryWindow) -> PowerWindowStats {
        let slice = samples(for: window)
        guard let last = slice.last else {
            return PowerWindowStats()
        }
        var sum = 0.0
        var peak = 0.0
        var low = Double.greatestFiniteMagnitude
        for s in slice {
            sum += s.cpuWatts
            if s.cpuWatts > peak { peak = s.cpuWatts }
            if s.cpuWatts < low { low = s.cpuWatts }
        }
        return PowerWindowStats(
            currentWatts: last.cpuWatts,
            averageWatts: sum / Double(slice.count),
            peakWatts: peak,
            minWatts: low == Double.greatestFiniteMagnitude ? 0 : low,
            sampleCount: slice.count
        )
    }

    // MARK: - 内部物理计算辅助

    static func normalizedVoltage(forMhz mhz: Double) -> Double {
        let table = oppVoltageTable
        guard let first = table.first, let last = table.last else { return 0.72 }
        if mhz <= first.mhz { return first.vNorm }
        if mhz >= last.mhz { return last.vNorm }
        for idx in 0..<(table.count - 1) {
            let a = table[idx]
            let b = table[idx + 1]
            if mhz >= a.mhz && mhz <= b.mhz {
                let t = (mhz - a.mhz) / max(1.0, b.mhz - a.mhz)
                return a.vNorm + t * (b.vNorm - a.vNorm)
            }
        }
        return last.vNorm
    }

    private func kernelClusterUtil(_ t: ThermalTelemetry, _ idx: Int) -> Int {
        switch idx {
        case 0: return t.c0UtilPct
        case 1: return t.c1UtilPct
        default: return t.c2UtilPct
        }
    }

    private func distributeByLoad(totalW: Double, thermal: ThermalTelemetry, cpuSnapshot: CpuLoadSnapshot) -> [Double] {
        let weights: [Double]
        if cpuSnapshot.valid {
            weights = cpuSnapshot.clusterUtilPct.map { Double(max(5, $0)) }
        } else {
            weights = [
                Double(max(5, thermal.c0UtilPct)),
                Double(max(5, thermal.c1UtilPct)),
                Double(max(5, thermal.c2UtilPct))
            ]
        }
        let sum = weights.reduce(0, +)
        return weights.map { totalW * ($0 / max(1.0, sum)) }
    }

    private func applyEma(rawTotal: Double, rawClusters: [Double]) -> (total: Double, clusters: [Double]) {
        guard let prev = smoothedTotalW else {
            smoothedTotalW = rawTotal
            smoothedClusterW = rawClusters
            return (rawTotal, rawClusters)
        }
        let nextTotal = Self.emaAlpha * rawTotal + (1.0 - Self.emaAlpha) * prev
        var nextClusters = [0.0, 0.0, 0.0]
        for i in 0..<3 {
            nextClusters[i] = Self.emaAlpha * rawClusters[i] + (1.0 - Self.emaAlpha) * smoothedClusterW[i]
        }
        smoothedTotalW = nextTotal
        smoothedClusterW = nextClusters
        return (nextTotal, nextClusters)
    }
}
