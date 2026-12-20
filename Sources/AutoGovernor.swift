import Darwin.Mach
import Foundation

/// 实时 CPU 负载采样结果（通过原生 host_processor_info 读取，不依赖 gov=3 内核统计）
struct CpuLoadSnapshot {
    var valid: Bool = false
    var avgBusyPct: Double = 0
    var peakCorePct: Double = 0
    var clusterUtilPct: [Int] = [0, 0, 0]
    var perCorePct: [Double] = []
}

/// 智能自适应调频引擎的三个运行档位
enum AutoPerfStage: String {
    case s0Quiet = "S0 静音巡航 (1.67 GHz)"
    case s1Boost = "S1 流畅提速 (2.52 GHz)"
    case s2Turbo = "S2 全力爆发 (3.42 GHz)"

    var shortTag: String {
        switch self {
        case .s0Quiet: return "S0 1.67G"
        case .s1Boost: return "S1 2.52G"
        case .s2Turbo: return "S2 3.42G"
        }
    }

    /// 各档位对应的内核调频参数（不覆盖用户单独选定的 EC 0x82 曲线）
    var sysctlPairs: [(String, Int32)] {
        switch self {
        case .s0Quiet:
            return [
                ("debug.x1e_cpufreq_gov", 0),
                ("debug.x1e_input_boost", 0),
                ("debug.x1e_ddr_bw_floor", 0),
                ("debug.x1e_gpu_opp_lock", 0),
                ("debug.x1e_gpu_anim_opp", 0),
                ("debug.x1e_gpu_compute_boost", 0),
                ("debug.x1e_gpu_dcvs_swap_opp", 3),
                ("debug.x1e_gpu_dcvs_target", 75),
                ("debug.x1e_thermal_limit_c", 80),
                ("debug.x1e_cpufreq_khz", 1670400)
            ]
        case .s1Boost:
            return [
                ("debug.x1e_cpufreq_gov", 0),
                ("debug.x1e_input_boost", 0),
                ("debug.x1e_ddr_bw_floor", 0),
                ("debug.x1e_gpu_opp_lock", 0),
                ("debug.x1e_gpu_anim_opp", 6),
                ("debug.x1e_gpu_compute_boost", 8),
                ("debug.x1e_gpu_dcvs_swap_opp", 4),
                ("debug.x1e_gpu_dcvs_target", 65),
                ("debug.x1e_thermal_limit_c", 85),
                ("debug.x1e_cpufreq_khz", 2515200)
            ]
        case .s2Turbo:
            return [
                ("debug.x1e_input_boost", 0),
                ("debug.x1e_ddr_bw_floor", 1),
                ("debug.x1e_gpu_opp_lock", 0),
                ("debug.x1e_gpu_anim_opp", 10),
                ("debug.x1e_gpu_compute_boost", 11),
                ("debug.x1e_gpu_dcvs_swap_opp", 6),
                ("debug.x1e_gpu_dcvs_target", 50),
                ("debug.x1e_thermal_limit_c", 95),
                ("debug.x1e_cpufreq_gov", 3)
            ]
        }
    }

    var expectedFixedKhz: Int? {
        switch self {
        case .s0Quiet: return 1670400
        case .s1Boost: return 2515200
        case .s2Turbo: return nil
        }
    }

    /// 核查实测内核态参数是否仍然吻合预期档位（如休眠唤醒被 PreSleep 遗留卡在 710MHz 时自动拉回）
    func matches(telemetry t: ThermalTelemetry) -> Bool {
        switch self {
        case .s0Quiet:
            return t.cpufreqGov == 0 && abs(t.cpufreqKhz - 1670400) < 20000
        case .s1Boost:
            return t.cpufreqGov == 0 && abs(t.cpufreqKhz - 2515200) < 20000
        case .s2Turbo:
            return t.cpufreqGov == 3
        }
    }
}

/// 基于 host_processor_info 的无权限 12 核真实 CPU 忙率采集器
final class CpuLoadSampler {
    private var prevCounters: [(busy: UInt64, total: UInt64)] = []

    func reset() {
        prevCounters.removeAll()
    }

    func sample() -> CpuLoadSnapshot {
        var numCPUsU: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUsU,
            &cpuInfo,
            &numCpuInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else {
            return CpuLoadSnapshot()
        }
        defer {
            let bytes = vm_size_t(MemoryLayout<integer_t>.stride * Int(numCpuInfo))
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), bytes)
        }

        let cpuCount = Int(numCPUsU)
        let stride = Int(CPU_STATE_MAX)
        var current: [(busy: UInt64, total: UInt64)] = []
        current.reserveCapacity(cpuCount)

        for i in 0..<cpuCount {
            let base = i * stride
            let user = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            let sys = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            let idle = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            let busy = user &+ sys &+ nice
            let total = busy &+ idle
            current.append((busy, total))
        }

        guard prevCounters.count == cpuCount else {
            prevCounters = current
            return CpuLoadSnapshot()
        }

        var sumPct = 0.0
        var peakPct = 0.0
        var clusterSum = [0.0, 0.0, 0.0]
        var clusterCnt = [0, 0, 0]
        var perCore: [Double] = []
        perCore.reserveCapacity(cpuCount)

        for i in 0..<cpuCount {
            let dBusy = current[i].busy >= prevCounters[i].busy ? (current[i].busy - prevCounters[i].busy) : 0
            let dTotal = current[i].total >= prevCounters[i].total ? (current[i].total - prevCounters[i].total) : 0
            let pct = dTotal > 0 ? (Double(dBusy) * 100.0 / Double(dTotal)) : 0.0
            perCore.append(pct)
            sumPct += pct
            if pct > peakPct { peakPct = pct }

            let clusterIdx = min(2, i / 4)
            clusterSum[clusterIdx] += pct
            clusterCnt[clusterIdx] += 1
        }
        prevCounters = current

        var snap = CpuLoadSnapshot()
        snap.valid = true
        snap.avgBusyPct = cpuCount > 0 ? (sumPct / Double(cpuCount)) : 0
        snap.peakCorePct = peakPct
        snap.perCorePct = perCore
        snap.clusterUtilPct = (0..<3).map { idx in
            clusterCnt[idx] > 0 ? Int((clusterSum[idx] / Double(clusterCnt[idx])).rounded()) : 0
        }
        return snap
    }
}

/// 抗微脉冲 + 滞后防抖的三阶梯全自动静音调频状态机（1 秒步进）
final class AutoGovernor {
    private(set) var stage: AutoPerfStage = .s0Quiet
    private(set) var lastCpuSnapshot = CpuLoadSnapshot()

    private var s1UpStreak = 0
    private var s2UpStreak = 0
    private var s1DownStreak = 0
    private var s0DownStreak = 0
    private var ticksInCurrentStage = 0
    private var thermalCoolHoldTicks = 0

    func resetToQuiet() {
        stage = .s0Quiet
        s1UpStreak = 0
        s2UpStreak = 0
        s1DownStreak = 0
        s0DownStreak = 0
        ticksInCurrentStage = 0
        thermalCoolHoldTicks = 0
    }

    /// 根据最新 CPU 真实采样和 SoC 最高温推进状态，若发生跨档切换则返回新目标档位
    func evaluate(cpu: CpuLoadSnapshot, maxTempC: Double, tsensValid: Bool) -> AutoPerfStage? {
        lastCpuSnapshot = cpu
        ticksInCurrentStage += 1
        if thermalCoolHoldTicks > 0 {
            thermalCoolHoldTicks -= 1
        }
        guard cpu.valid else { return nil }

        let avg = cpu.avgBusyPct
        let peak = cpu.peakCorePct
        let tempOkForS2 = !tsensValid || maxTempC < (thermalCoolHoldTicks > 0 ? 74.0 : 78.0)
        let tempOverS2Limit = tsensValid && maxTempC >= 82.0

        let wantsS2 = (avg >= 45.0) || (peak >= 85.0 && avg >= 25.0)
        let wantsS1 = (peak >= 65.0) || (avg >= 22.0)

        var nextStage: AutoPerfStage?

        switch stage {
        case .s0Quiet:
            if wantsS2 && tempOkForS2 {
                s2UpStreak += 1
                s1UpStreak += 1
            } else if wantsS1 {
                s2UpStreak = 0
                s1UpStreak += 1
            } else {
                s2UpStreak = 0
                s1UpStreak = 0
            }

            if s2UpStreak >= 2 {
                nextStage = .s2Turbo
            } else if s1UpStreak >= 2 {
                nextStage = .s1Boost
            }

        case .s1Boost:
            if wantsS2 && tempOkForS2 {
                s2UpStreak += 1
            } else {
                s2UpStreak = 0
            }

            if avg < 14.0 && peak < 45.0 {
                s0DownStreak += 1
            } else {
                s0DownStreak = 0
            }

            if s2UpStreak >= 2 {
                nextStage = .s2Turbo
            } else if s0DownStreak >= 8 {
                nextStage = .s0Quiet
            }

        case .s2Turbo:
            if tempOverS2Limit && ticksInCurrentStage >= 4 {
                thermalCoolHoldTicks = 12
                nextStage = .s1Boost
                break
            }

            if avg < 30.0 && peak < 65.0 {
                s1DownStreak += 1
            } else {
                s1DownStreak = 0
            }

            if s1DownStreak >= 6 {
                nextStage = .s1Boost
            }
        }

        if let target = nextStage, target != stage {
            stage = target
            s1UpStreak = 0
            s2UpStreak = 0
            s1DownStreak = 0
            s0DownStreak = 0
            ticksInCurrentStage = 0
            return target
        }
        return nil
    }
}
