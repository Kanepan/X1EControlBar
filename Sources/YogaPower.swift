import Foundation

struct PLDSample {
    let stamp: UInt64
    let window: String
    let clusters: [Int]
    let gpuRaw: Int
    let usbIn: Int
    let usbOut: Int
    let system: Int

    init?(_ payload: Substring, window: String) {
        let fields = payload.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 8, let stamp = UInt64(fields[0]), stamp > 0 else { return nil }
        let values = fields.dropFirst().compactMap { Int32($0).map(Int.init) }
        guard values.count == 7, values[6] > 0 else { return nil }
        self.stamp = stamp
        self.window = window
        clusters = Array(values.prefix(3))
        gpuRaw = values[3]
        usbIn = values[4]
        usbOut = values[5]
        system = values[6]
    }

    var systemW: Double { Double(system) / 1000 }
    var clusterW: [Double]? {
        clusters.allSatisfy { $0 >= 0 } ? clusters.map { Double($0) / 1000 } : nil
    }
}

struct PLDReader {
    private var stamps: [String: UInt64] = [:]

    mutating func next(_ line: String) -> PLDSample? {
        var fresh = [String: PLDSample]()
        for token in line.split(separator: " ") {
            let pair = token.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0] == "ms1000" || pair[0] == "ms100" else { continue }
            let key = String(pair[0])
            guard let sample = PLDSample(pair[1], window: key) else { continue }
            // 两个窗口分别确认时戳前进。DSP 重置后的第一帧只作基准。
            if let last = stamps[key], sample.stamp > last { fresh[key] = sample }
            stamps[key] = sample.stamp
        }
        return fresh["ms1000"] ?? fresh["ms100"]
    }
}

struct IdleStatus {
    var state = "—"
    var ok = "—"
    var errors = "—"
    var status = "不可用"

    init(_ line: String = "") {
        var values: [Substring: Substring] = [:]
        for token in line.split(separator: " ") {
            let pair = token.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { values[pair[0]] = pair[1] }
        }
        guard let raw = values["state"], raw.hasPrefix("0x"),
              let value = UInt32(raw.dropFirst(2), radix: 16) else { return }
        state = "0x" + String(value, radix: 16)
        ok = values["ok"].flatMap { UInt64($0) }.map(String.init) ?? "—"
        errors = values["err"].flatMap { UInt64($0) }.map(String.init) ?? "—"
        if values["fallback"] == "1" { status = "已回退" }
        else if values["enabled"] == "1" { status = "已启用" }
        else if values["enabled"] == "0" { status = "已停用" }
    }
}

enum YogaMode: String, CaseIterable {
    case smart = "智能"
    case monitor = "仅监控"
    case manual = "手动"
}

/// 保留内核的动态调频和热保护。仅在电池供电时临时降低 GPU 加速下限。
struct BatteryGPU {
    private static let limits: [(String, Int32)] = [
        ("debug.x1e_gpu_anim_opp", 0), ("debug.x1e_gpu_dcvs_swap_opp", 3),
        ("debug.x1e_gpu_dcvs_target", 75)
    ]
    private var originals: [(key: String, old: Int32, applied: Int32)] = []
    private var active = false
    private var failed = false
    var needsRestore: Bool { !originals.isEmpty }

    mutating func update(onBattery: Bool, read: (String) -> Int32?,
                         write: (String, Int32) -> Bool) -> String {
        if !onBattery {
            active = false
            failed = false
            return restore(read: read, write: write) ? "保留系统策略" : "恢复失败，请检查 GPU 参数"
        }
        if failed || (!active && needsRestore) { return "GPU 策略异常，请切到仅监控检查恢复" }
        if active { return "离电 GPU 节能" }
        guard read("debug.x1e_cpufreq_gov") == 3, read("debug.x1e_gpu_opp_lock") == 0 else {
            return "需要动态调频 gov=3 和未锁定的 GPU"
        }
        let values = Self.limits.compactMap { read($0.0) }
        guard values.count == Self.limits.count else { return "缺少 GPU 接口，未接管" }
        for ((key, limit), old) in zip(Self.limits, values) {
            let target = key.hasSuffix("_target") ? max(old, limit) : min(old, limit)
            if old == target { continue }
            guard write(key, target) else { failed = true; break }
            originals.append((key, old, target))
            if read(key) != target { failed = true; break }
        }
        if failed {
            return restore(read: read, write: write) ? "写入失败，已回退" : "部分恢复失败，请检查 GPU 参数"
        }
        active = true
        return "离电 GPU 节能"
    }

    private mutating func restore(read: (String) -> Int32?, write: (String, Int32) -> Bool) -> Bool {
        originals.removeAll { item in
            guard let current = read(item.key) else { return false }
            // 其他控制器已改写的值归还给它管理。
            if current != item.applied { return true }
            return write(item.key, item.old) && read(item.key) == item.old
        }
        return originals.isEmpty
    }
}

struct PowerCapture {
    let duration: Int
    private(set) var rows = ["time_unix,mode,ac,window,stamp,sys_mw,c0_mw,c1_mw,c2_mw,gpu_unverified_mw,usb_in_mw,usb_out_mw,cpu_source,cpu_w,battery_signed_w,c0_mhz,c1_mhz,c2_mhz,gpu_mhz,tsens_max_c,gpu_c,psci,ok,err,ddr_llcc_requests,vpu_enc,vpu_dec,cstat_enabled,panel_millihz,brightness_pct"]
    private var sum = 0
    private var count = 0
    var remaining: Int { duration - rows.count + 1 }
    var summary: String {
        guard count > 0 else { return "没有有效的 PLD 整机样本" }
        return String(format: "SYS 均值 %.2f W · %d 个有效点", Double(sum) / Double(count) / 1000, count)
    }

    init(minutes: Int) { duration = minutes * 60 }

    mutating func append(mode: YogaMode, battery b: BatteryTelemetry, thermal t: ThermalTelemetry, power p: CpuPowerSnapshot) {
        let pl = p.pld
        var fields = [String(Date().timeIntervalSince1970), mode.rawValue,
                      b.powerSourceKnown ? (b.externalConnected ? "1" : "0") : ""]
        if let pl = pl {
            fields += [pl.window, String(pl.stamp), String(pl.system)]
            fields += (pl.clusters + [pl.gpuRaw, pl.usbIn, pl.usbOut]).map { $0 < 0 ? "" : String($0) }
            sum += pl.system
            count += 1
        } else {
            fields += Array(repeating: "", count: 9)
        }
        fields += [p.source.rawValue, String(p.totalWatts), b.voltageMv > 0 ? String(b.powerWatts) : ""]
        fields += [t.c0Mhz, t.c1Mhz, t.c2Mhz, t.gpuCurMhz].map { $0 > 0 ? String($0) : "" }
        fields += [t.tsensValid ? String(t.maxTempC) : "", t.tsensValid ? String(t.gpuTempC) : "",
                   t.idle.state, t.idle.ok, t.idle.errors, t.memoryRequests.replacingOccurrences(of: ",", with: "/")]
        fields += t.counters
        rows.append(fields.joined(separator: ","))
    }
}
