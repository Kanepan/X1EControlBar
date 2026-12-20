import SwiftUI

/// CPU 实时功率与动态曲线卡片（纯 SwiftUI Canvas 实现，零第三方依赖，支持悬停读数与电池整机功耗对比）
struct PowerCurveView: View {
    @ObservedObject var store: TelemetryStore
    @State private var hoverRatio: CGFloat? = nil

    private var accentColor: Color {
        Self.powerColor(for: store.cpuPower.totalWatts)
    }

    private var hasAnyBatteryOverlayData: Bool {
        store.powerHistory.contains { $0.batterySystemWatts != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            chartToolbar
            curveCanvas
            clusterBreakdownRow
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - 顶部实时功率数值与均值/峰值统计

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label("CPU 实时功率", systemImage: "bolt.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    sourceBadge
                }

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.1f", store.cpuPower.totalWatts))
                        .font(.system(size: 27, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(accentColor)
                        .contentTransition(.numericText())
                    Text("W")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)

                    if let sysW = store.cpuPower.batterySystemWatts {
                        Text(String(format: "· 整机 %.1fW", sysW))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.teal)
                            .padding(.leading, 4)
                    }
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                statPill(label: "均值", value: String(format: "%.1fW", store.powerStats.averageWatts), tint: .secondary)
                statPill(label: "峰值", value: String(format: "%.1fW", store.powerStats.peakWatts), tint: Self.powerColor(for: store.powerStats.peakWatts))
            }
        }
    }

    private var sourceBadge: some View {
        let tint: Color
        switch store.cpuPower.source {
        case .hardwareSysctl: tint = .green
        case .x1ePhysicsModel: tint = .blue
        case .demoSimulated: tint = .orange
        }
        let tip: String
        switch store.cpuPower.source {
        case .hardwareSysctl:
            tip = "来自 X1E 内核硬件功率接口实测读数"
        case .x1ePhysicsModel:
            tip = store.cpuPower.batteryClamped
                ? "基于 X1E-78-100 频点/12核忙率/温度物理模型估算（已按离电整机实测功耗自校验）"
                : "基于 X1E-78-100 13档 OPP 频点、12核真实忙率与 SoC 温度漏电模型实时估算"
        case .demoSimulated:
            tip = "当前为演示模拟波形（--demo / X1E_DEMO_MODE=1）"
        }
        return Text(store.cpuPower.source.shortBadge)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.14)))
            .help(tip)
    }

    private func statPill(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    // MARK: - 时间窗切换与电池整机参考线开关

    private var chartToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(PowerHistoryWindow.allCases) { window in
                    let isSelected = (store.selectedWindow == window)
                    Button {
                        store.selectWindow(window)
                    } label: {
                        Text(window.shortTitle)
                            .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(isSelected ? Color.primary.opacity(0.12) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Capsule().fill(Color.primary.opacity(0.05)))

            Spacer()

            Button {
                store.showBatterySystemOverlay.toggle()
            } label: {
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(store.showBatterySystemOverlay && hasAnyBatteryOverlayData ? Color.teal : Color.secondary.opacity(0.45))
                        .frame(width: 10, height: 2)
                    Text("整机对比")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(store.showBatterySystemOverlay && hasAnyBatteryOverlayData ? Color.teal : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill((store.showBatterySystemOverlay && hasAnyBatteryOverlayData ? Color.teal : Color.primary).opacity(0.08))
                )
            }
            .buttonStyle(.plain)
            .help("离电时叠加电池端实测整机功耗虚线（外接电源时无放电数据）")
        }
    }

    // MARK: - Canvas 平滑功率曲线画布

    private var curveCanvas: some View {
        let samples = store.powerHistory
        let yMax = computeYAxisMax(samples: samples)
        let hoveredSample = sampleAtHover(samples: samples)

        return ZStack(alignment: .topLeading) {
            Canvas { context, size in
                let padTop: CGFloat = 10
                let padBottom: CGFloat = 16
                let padLeft: CGFloat = 4
                let padRight: CGFloat = 34
                let plotW = max(10, size.width - padLeft - padRight)
                let plotH = max(10, size.height - padTop - padBottom)
                let plotRect = CGRect(x: padLeft, y: padTop, width: plotW, height: plotH)

                // 1. 背景水平虚线参考网格与右侧纵轴刻度
                let gridLevels: [Double] = [0.0, yMax * 0.5, yMax]
                for level in gridLevels {
                    let normY = CGFloat(level / max(1.0, yMax))
                    let y = plotRect.maxY - normY * plotRect.height
                    var gridPath = Path()
                    gridPath.move(to: CGPoint(x: plotRect.minX, y: y))
                    gridPath.addLine(to: CGPoint(x: plotRect.maxX, y: y))
                    context.stroke(
                        gridPath,
                        with: .color(Color.primary.opacity(level == 0 ? 0.14 : 0.08)),
                        style: StrokeStyle(lineWidth: 0.75, dash: level == 0 ? [] : [3, 3])
                    )

                    let labelText = level == 0 ? "0W" : String(format: "%.0fW", level)
                    context.draw(
                        Text(labelText)
                            .font(.system(size: 9, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary),
                        at: CGPoint(x: plotRect.maxX + 16, y: y),
                        anchor: .center
                    )
                }

                guard !samples.isEmpty else { return }

                let capacity = max(2, store.selectedWindow.rawValue)
                let count = samples.count
                let stepX = plotRect.width / CGFloat(capacity - 1)
                let startIndex = capacity - count

                func pointFor(index: Int, watts: Double) -> CGPoint {
                    let x = plotRect.minX + CGFloat(startIndex + index) * stepX
                    let clampedW = min(yMax, max(0, watts))
                    let y = plotRect.maxY - CGFloat(clampedW / max(1.0, yMax)) * plotRect.height
                    return CGPoint(x: x, y: y)
                }

                // 2. 可选：电池实测整机功耗虚线（仅绘制有效连续片段）
                if store.showBatterySystemOverlay {
                    var segPoints: [CGPoint] = []
                    for (idx, s) in samples.enumerated() {
                        if let bw = s.batterySystemWatts {
                            segPoints.append(pointFor(index: idx, watts: bw))
                        } else if segPoints.count >= 2 {
                            let overlayPath = Self.smoothLinePath(points: segPoints)
                            context.stroke(
                                overlayPath,
                                with: .color(Color.teal.opacity(0.65)),
                                style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [4, 3])
                            )
                            segPoints.removeAll()
                        } else {
                            segPoints.removeAll()
                        }
                    }
                    if segPoints.count >= 2 {
                        let overlayPath = Self.smoothLinePath(points: segPoints)
                        context.stroke(
                            overlayPath,
                            with: .color(Color.teal.opacity(0.65)),
                            style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [4, 3])
                        )
                    }
                }

                // 3. CPU 实时功率主曲线与渐变面积填充
                let cpuPoints = samples.enumerated().map { idx, s in
                    pointFor(index: idx, watts: s.cpuWatts)
                }
                let linePath = Self.smoothLinePath(points: cpuPoints)

                if let firstPt = cpuPoints.first, let lastPt = cpuPoints.last {
                    var fillPath = linePath
                    fillPath.addLine(to: CGPoint(x: lastPt.x, y: plotRect.maxY))
                    fillPath.addLine(to: CGPoint(x: firstPt.x, y: plotRect.maxY))
                    fillPath.closeSubpath()

                    let areaGradient = Gradient(colors: [
                        accentColor.opacity(0.32),
                        accentColor.opacity(0.08),
                        accentColor.opacity(0.01)
                    ])
                    context.fill(
                        fillPath,
                        with: .linearGradient(
                            areaGradient,
                            startPoint: CGPoint(x: plotRect.midX, y: plotRect.minY),
                            endPoint: CGPoint(x: plotRect.midX, y: plotRect.maxY)
                        )
                    )
                }

                context.stroke(
                    linePath,
                    with: .color(accentColor),
                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                )

                // 4. 末尾实时脉冲光点
                if let lastPt = cpuPoints.last {
                    let haloRect = CGRect(x: lastPt.x - 5.5, y: lastPt.y - 5.5, width: 11, height: 11)
                    context.fill(Path(ellipseIn: haloRect), with: .color(accentColor.opacity(0.25)))
                    let dotRect = CGRect(x: lastPt.x - 3, y: lastPt.y - 3, width: 6, height: 6)
                    context.fill(Path(ellipseIn: dotRect), with: .color(accentColor))
                    context.stroke(Path(ellipseIn: dotRect), with: .color(Color.white.opacity(0.9)), lineWidth: 1)
                }

                // 5. 鼠标悬停垂直准星与高亮点
                if let hovered = hoveredSample {
                    let pt = pointFor(index: hovered.index, watts: hovered.sample.cpuWatts)
                    var vLine = Path()
                    vLine.move(to: CGPoint(x: pt.x, y: plotRect.minY))
                    vLine.addLine(to: CGPoint(x: pt.x, y: plotRect.maxY))
                    context.stroke(
                        vLine,
                        with: .color(Color.primary.opacity(0.35)),
                        style: StrokeStyle(lineWidth: 1, dash: [2, 2])
                    )
                    let markerRect = CGRect(x: pt.x - 3.5, y: pt.y - 3.5, width: 7, height: 7)
                    context.fill(Path(ellipseIn: markerRect), with: .color(accentColor))
                    context.stroke(Path(ellipseIn: markerRect), with: .color(.white), lineWidth: 1.5)
                }

                // 6. 底部时间轴起点/终点标注
                let leftAxisLabel = store.selectedWindow == .oneMinute ? "-60s" : "-5m"
                context.draw(
                    Text(leftAxisLabel)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.tertiary),
                    at: CGPoint(x: plotRect.minX + 12, y: size.height - 6),
                    anchor: .center
                )
                context.draw(
                    Text("实时")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.tertiary),
                    at: CGPoint(x: plotRect.maxX - 10, y: size.height - 6),
                    anchor: .center
                )
            }
            .frame(height: 116)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    // 与 Canvas 内边距对齐（左侧 4pt，右侧 34pt）
                    let width: CGFloat = 330
                    let norm = (location.x - 4) / max(1, width - 38)
                    hoverRatio = min(1, max(0, norm))
                case .ended:
                    hoverRatio = nil
                }
            }

            if let hovered = hoveredSample {
                hoverBadge(sample: hovered.sample, secondsAgo: samples.count - 1 - hovered.index)
                    .padding(.leading, 6)
                    .padding(.top, 4)
                    .transition(.opacity)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
    }

    private func hoverBadge(sample: PowerHistorySample, secondsAgo: Int) -> some View {
        let timeLabel = secondsAgo == 0 ? "此刻" : "-\(secondsAgo)s"
        let sysPart = sample.batterySystemWatts.map { String(format: " · 整机 %.1fW", $0) } ?? ""
        let text = "\(timeLabel)  CPU \(String(format: "%.1fW", sample.cpuWatts))\(sysPart) · \(String(format: "%.0f°C", sample.socTempC)) · \(String(format: "%.0f%%", sample.avgBusyPct))"
        return Text(text)
            .font(.system(size: 10, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            )
    }

    // MARK: - 底部三簇频点/负载/功率分解 + GPU 摘要

    private var clusterBreakdownRow: some View {
        let t = store.thermal
        let snap = store.cpuSnapshot
        let fallbackMhz = max(710, t.cpufreqKhz / 1000)
        let mhzList = [
            t.c0Mhz > 0 ? t.c0Mhz : fallbackMhz,
            t.c1Mhz > 0 ? t.c1Mhz : fallbackMhz,
            t.c2Mhz > 0 ? t.c2Mhz : fallbackMhz
        ]
        let utilList: [Int] = [
            (t.cpufreqGov == 0 && snap.valid) ? snap.clusterUtilPct[0] : max(t.c0UtilPct, snap.valid ? snap.clusterUtilPct[0] : 0),
            (t.cpufreqGov == 0 && snap.valid) ? snap.clusterUtilPct[1] : max(t.c1UtilPct, snap.valid ? snap.clusterUtilPct[1] : 0),
            (t.cpufreqGov == 0 && snap.valid) ? snap.clusterUtilPct[2] : max(t.c2UtilPct, snap.valid ? snap.clusterUtilPct[2] : 0)
        ]

        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { idx in
                    let watts = idx < store.cpuPower.clusterWatts.count ? store.cpuPower.clusterWatts[idx] : 0
                    clusterCell(
                        name: "C\(idx)",
                        ghz: Double(mhzList[idx]) / 1000.0,
                        utilPct: min(100, max(0, utilList[idx])),
                        watts: watts
                    )
                }
            }

            HStack(spacing: 8) {
                let loadDesc = snap.valid
                    ? String(format: "CPU 整机 %.0f%% · 峰值核 %.0f%%", snap.avgBusyPct, snap.peakCorePct)
                    : "CPU 负载采样中…"
                Text(loadDesc)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Spacer()

                let slumberLabel = t.gpuSlumbering ? "休眠" : (t.gpuSlumberMode > 0 ? "自动休眠" : "常亮")
                Text("GPU \(t.gpuCurMhz) MHz · \(slumberLabel)")
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func clusterCell(name: String, ghz: Double, utilPct: Int, watts: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(name)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.1fW", watts))
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(Self.powerColor(for: watts * 3.0))
                        .frame(width: max(2, geo.size.width * CGFloat(utilPct) / 100.0))
                }
            }
            .frame(height: 3.5)

            HStack {
                Text(String(format: "%.2fG", ghz))
                    .font(.system(size: 9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(utilPct)%")
                    .font(.system(size: 9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    // MARK: - 曲线几何与色彩工具

    private func computeYAxisMax(samples: [PowerHistorySample]) -> Double {
        var maxVal = 4.0
        for s in samples {
            if s.cpuWatts > maxVal { maxVal = s.cpuWatts }
            if store.showBatterySystemOverlay, let bw = s.batterySystemWatts, bw > maxVal {
                maxVal = bw
            }
        }
        let target = maxVal * 1.25
        let steps: [Double] = [8, 12, 16, 24, 32, 40, 50, 65]
        for step in steps {
            if target <= step { return step }
        }
        return ceil(target / 10.0) * 10.0
    }

    private func sampleAtHover(samples: [PowerHistorySample]) -> (index: Int, sample: PowerHistorySample)? {
        guard let ratio = hoverRatio, !samples.isEmpty else { return nil }
        let capacity = max(2, store.selectedWindow.rawValue)
        let startIndex = capacity - samples.count
        let virtualIdx = Int((ratio * CGFloat(capacity - 1)).rounded())
        let actualIdx = virtualIdx - startIndex
        guard actualIdx >= 0 && actualIdx < samples.count else { return nil }
        return (actualIdx, samples[actualIdx])
    }

    static func smoothLinePath(points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 1 {
            path.addLine(to: CGPoint(x: first.x + 1, y: first.y))
            return path
        }
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<points.count {
            let prev = points[i - 1]
            let curr = points[i]
            let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
            if i == 1 {
                path.addLine(to: mid)
            } else {
                path.addQuadCurve(to: mid, control: prev)
            }
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    static func powerColor(for watts: Double) -> Color {
        if watts <= 5.0 {
            return Color(red: 0.14, green: 0.66, blue: 0.94)
        } else if watts <= 15.0 {
            return Color(red: 0.95, green: 0.60, blue: 0.14)
        } else {
            return Color(red: 0.94, green: 0.33, blue: 0.28)
        }
    }
}
