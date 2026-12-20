import Foundation

@main
struct YogaTests {
    static func main() throws {
        if CommandLine.arguments.count == 3 {
            try replay(log: CommandLine.arguments[1], csv: CommandLine.arguments[2])
            return
        }
        var reader = PLDReader()
        let row = "ms100=41434315933,230,250,280,0,28900,0,12870 ms1000=41428566247,1740,250,1160,0,29370,0,16110"
        precondition(reader.next(row) == nil)
        let next = "ms100=41457302094,280,250,320,0,28440,0,12720 ms1000=41447697991,380,260,500,0,29090,0,13330"
        let pl = reader.next(next)!
        precondition(pl.window == "ms1000" && pl.systemW == 13.33 && pl.usbIn == 29090)
        precondition(reader.next(next) == nil && reader.next(row) == nil)
        precondition(reader.next("ms1000=NA ms100=41457302094,280,250,320,0,28440,0,12720")?.system == 12720)
        precondition(reader.next("ms100=5,0,,4,5,6,7,8") == nil)
        precondition(PLDSample("12,-1,1,2,3,4,5,6", window: "ms100")?.clusterW == nil)
        print("PASS 1 PLD two windows, reset, invalid")
        var thermal = ThermalTelemetry()
        thermal.pld = pl
        thermal.hardwareCpuPowerMw = 9000
        var battery = BatteryTelemetry()
        battery.externalConnected = true
        let snap = CpuPowerEstimator().estimate(thermal: thermal, battery: battery, cpuSnapshot: CpuLoadSnapshot())
        precondition(snap.clusterWatts == [0.38,0.26,0.50] && abs(snap.totalWatts - 1.14) < 0.001)
        precondition(snap.batterySystemWatts == 13.33)
        print("PASS 2 AC power and clusters")
        precondition(IdleStatus("enabled=1 state=0x4 fallback=0 ok=20 err=0").state == "0x4")
        precondition(IdleStatus("enabled=1 state=0x4000000 fallback=1").status == "已回退")
        print("PASS 3 PSCI")
        var capture = PowerCapture(minutes: 3)
        for p in [snap, CpuPowerSnapshot()] {
            capture.append(mode: .smart, battery: battery, thermal: thermal, power: p)
        }
        precondition(capture.rows.allSatisfy { $0.components(separatedBy: ",").count == 30 })
        precondition(capture.remaining == 178 && capture.summary.contains("13.33"))
        print("PASS 4 CSV")
        var policy = BatteryGPU()
        let original: [String:Int32] = ["debug.x1e_cpufreq_gov":3, "debug.x1e_gpu_opp_lock":0,
            "debug.x1e_gpu_anim_opp":10, "debug.x1e_gpu_dcvs_swap_opp":6, "debug.x1e_gpu_dcvs_target":50]
        var values = original
        var writes = 0
        func write(_ key: String, _ value: Int32) -> Bool { writes += 1; values[key] = value; return true }
        func run(_ dc: Bool) { _ = policy.update(onBattery: dc, read: { values[$0] }, write: write) }
        run(false)
        precondition(writes == 0)
        run(true)
        run(true)
        precondition(writes == 3 && values["debug.x1e_gpu_dcvs_swap_opp"] == 3)
        run(false)
        precondition(values == original)
        print("PASS 5 AC DC AC")
        _ = policy.update(onBattery: true, read: { values[$0] }, write: { !$0.hasSuffix("target") && write($0,$1) })
        precondition(values == original)
        run(false)
        run(true)
        values["debug.x1e_gpu_anim_opp"] = 5
        run(false)
        precondition(values["debug.x1e_gpu_anim_opp"] == 5)
        print("PASS 6 rollback and external changes")
    }

    // 对照同一批采样的历史 CSV，按硬件时戳配对，不依赖机器当前的传感器。
    static func replay(log: String, csv: String) throws {
        let raw = try String(contentsOfFile: log, encoding: .utf8)
        let expected = try String(contentsOfFile: csv, encoding: .utf8).split(whereSeparator: \.isNewline).dropFirst()
        var reader = PLDReader()
        let estimator = CpuPowerEstimator()
        var samples = [UInt64: CpuPowerSnapshot]()
        for line in raw.split(whereSeparator: \.isNewline) where line.hasPrefix("debug.x1e_power ") {
            guard let sample = reader.next(String(line)), sample.window == "ms1000" else { continue }
            var t = ThermalTelemetry()
            t.pld = sample
            samples[sample.stamp] = estimator.recordSample(thermal: t, battery: BatteryTelemetry(), cpuSnapshot: CpuLoadSnapshot())
        }
        var sys = 0.0, cpu = 0.0
        var count = 0
        for line in expected {
            let fields = line.components(separatedBy: ",")
            guard Double(fields[0])! >= 6, fields[18] == "1" else { continue }
            let sample = samples[UInt64(fields[1])!]!
            let system = sample.pld!.systemW
            precondition(abs(system - Double(fields[2])!) < 0.0001)
            precondition(abs(sample.totalWatts - Double(fields[3])!) < 0.0001)
            sys += system
            cpu += sample.totalWatts
            count += 1
        }
        precondition(count > 0)
        print("PASS replay", count, "SYS", sys / Double(count), "CPU", cpu / Double(count))
    }
}
