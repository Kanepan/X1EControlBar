import Foundation

/// 独立命令行单元测试：验证 CpuPowerEstimator 的硬件优先探测、X1E-78-100 物理单调性、典型档位区间、离电约束与环形缓冲
func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("❌ 断言失败: \(msg)\n", stderr)
        exit(1)
    }
}

func makeThermal(mhz: Int, tempC: Double, hwMw: Int? = nil, gov: Int = 0) -> ThermalTelemetry {
    var t = ThermalTelemetry()
    t.c0Mhz = mhz
    t.c1Mhz = mhz
    t.c2Mhz = mhz
    t.cpufreqKhz = mhz * 1000
    t.cpufreqGov = gov
    t.maxTempC = tempC
    t.tsensValid = true
    t.ecTempC = Int(tempC - 6)
    t.ecFanRpm = 0
    t.hardwareCpuPowerMw = hwMw
    return t
}

func makeCpu(util: Int) -> CpuLoadSnapshot {
    var c = CpuLoadSnapshot()
    c.valid = true
    c.avgBusyPct = Double(util)
    c.peakCorePct = Double(util)
    c.clusterUtilPct = [util, util, util]
    return c
}

func makeBattery(external: Bool, dischargeWatts: Double = 0) -> BatteryTelemetry {
    var b = BatteryTelemetry()
    b.externalConnected = external
    b.voltageMv = 8000
    if !external && dischargeWatts > 0 {
        b.instantAmperageMa = -Int((dischargeWatts * 1_000_000.0) / 8000.0)
    }
    return b
}

@main
struct EstimatorTestRunner {
static func main() {
// 测试 1：硬件直出 sysctl 优先逻辑
do {
    let est = CpuPowerEstimator()
    let snap = est.estimate(
        thermal: makeThermal(mhz: 1670, tempC: 50, hwMw: 7850),
        battery: makeBattery(external: true),
        cpuSnapshot: makeCpu(util: 20)
    )
    assertTrue(snap.source == .hardwareSysctl, "硬件 sysctl 存在时来源必须为 hardwareSysctl")
    assertTrue(abs(snap.totalWatts - 7.85) < 0.01, "硬件直出功率换算误差过大: \(snap.totalWatts)")
    print("✅ [1/5] 硬件直出功率优先探测通过 (\(String(format: "%.2f", snap.totalWatts)) W)")
}

// 测试 2：物理单调性（频率、忙率、温度漏电）
do {
    let batt = makeBattery(external: true)
    let f710 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 710, tempC: 48), battery: batt, cpuSnapshot: makeCpu(util: 50)).totalWatts
    let f1670 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 1670, tempC: 48), battery: batt, cpuSnapshot: makeCpu(util: 50)).totalWatts
    let f2515 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 2515, tempC: 48), battery: batt, cpuSnapshot: makeCpu(util: 50)).totalWatts
    let f3418 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 3418, tempC: 48), battery: batt, cpuSnapshot: makeCpu(util: 50)).totalWatts
    assertTrue(f3418 > f2515 && f2515 > f1670 && f1670 > f710, "频率单调性失败: \(f710) < \(f1670) < \(f2515) < \(f3418)")

    let u10 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 1670, tempC: 48), battery: batt, cpuSnapshot: makeCpu(util: 10)).totalWatts
    let u70 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 1670, tempC: 48), battery: batt, cpuSnapshot: makeCpu(util: 70)).totalWatts
    assertTrue(u70 > u10, "忙率单调性失败: \(u70) <= \(u10)")

    let t40 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 1670, tempC: 40), battery: batt, cpuSnapshot: makeCpu(util: 0)).totalWatts
    let t80 = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 1670, tempC: 80), battery: batt, cpuSnapshot: makeCpu(util: 0)).totalWatts
    assertTrue(t80 > t40, "温度静态漏电单调性失败: \(t80) <= \(t40)")
    print("✅ [2/5] 物理单调性验证通过 (710M=\(String(format: "%.2f", f710))W < 1.67G=\(String(format: "%.2f", f1670))W < 2.52G=\(String(format: "%.2f", f2515))W < 3.42G=\(String(format: "%.2f", f3418))W)")
}

// 测试 3：X1E-78-100 典型运行档位合理区间校验
do {
    let batt = makeBattery(external: true)
    let idleW = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 1670, tempC: 42), battery: batt, cpuSnapshot: makeCpu(util: 0)).totalWatts
    let s0LightW = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 1670, tempC: 46), battery: batt, cpuSnapshot: makeCpu(util: 12)).totalWatts
    let s1MidW = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 2515, tempC: 60), battery: batt, cpuSnapshot: makeCpu(util: 40)).totalWatts
    let s2FullW = CpuPowerEstimator().estimate(thermal: makeThermal(mhz: 3418, tempC: 82), battery: batt, cpuSnapshot: makeCpu(util: 100)).totalWatts

    assertTrue(idleW >= 0.3 && idleW <= 1.2, "闲置功率超出合理区间: \(idleW)")
    assertTrue(s0LightW >= 1.0 && s0LightW <= 3.5, "S0 轻载功率超出合理区间: \(s0LightW)")
    assertTrue(s1MidW >= 5.0 && s1MidW <= 12.0, "S1 中载功率超出合理区间: \(s1MidW)")
    assertTrue(s2FullW >= 28.0 && s2FullW <= 42.0, "S2 满载功率超出合理区间: \(s2FullW)")
    print("✅ [3/5] X1E-78-100 典型功率区间通过 (闲置=\(String(format: "%.2f", idleW))W, S0轻载=\(String(format: "%.2f", s0LightW))W, S1中载=\(String(format: "%.2f", s1MidW))W, S2满载=\(String(format: "%.2f", s2FullW))W)")
}

// 测试 4：离电物理上界自校验
do {
    let est = CpuPowerEstimator()
    let snap = est.estimate(
        thermal: makeThermal(mhz: 3418, tempC: 70),
        battery: makeBattery(external: false, dischargeWatts: 6.0),
        cpuSnapshot: makeCpu(util: 80)
    )
    assertTrue(snap.batteryClamped, "离电高估场景应触发整机功率上界自校验")
    assertTrue(snap.totalWatts <= 4.85, "离电自校验后 CPU 功率不应高于整机放电减基底: \(snap.totalWatts)")
    print("✅ [4/5] 离电物理上界自校验通过 (整机放电 6.0W -> CPU 约束至 \(String(format: "%.2f", snap.totalWatts))W)")
}

// 测试 5：环形缓冲容量与统计校验
do {
    let est = CpuPowerEstimator()
    let batt = makeBattery(external: true)
    let now = Date()
    for i in 0..<1900 {
        let util = (i % 50 == 0) ? 90 : 15
        est.recordSample(
            thermal: makeThermal(mhz: 1670, tempC: 48),
            battery: batt,
            cpuSnapshot: makeCpu(util: util),
            timestamp: now.addingTimeInterval(Double(i))
        )
    }
    assertTrue(est.history.count == CpuPowerEstimator.maxHistoryCount, "环形缓冲上限应锁定 1800，实际 \(est.history.count)")
    let s1m = est.samples(for: .oneMinute)
    let s5m = est.samples(for: .fiveMinutes)
    assertTrue(s1m.count == 60, "1分钟切片应为 60 点，实际 \(s1m.count)")
    assertTrue(s5m.count == 300, "5分钟切片应为 300 点，实际 \(s5m.count)")
    let stats = est.stats(for: .oneMinute)
    assertTrue(!stats.averageWatts.isNaN && stats.peakWatts >= stats.averageWatts && stats.averageWatts >= stats.minWatts, "统计指标异常")
    print("✅ [5/5] 环形缓冲与统计验证通过 (1m 均值=\(String(format: "%.2f", stats.averageWatts))W, 峰值=\(String(format: "%.2f", stats.peakWatts))W)")
}

print("🎉 全部 5 组 CpuPowerEstimator 自动化断言通过！")
}
}
