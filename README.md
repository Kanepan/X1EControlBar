# X1EControlBar 1.5.0 · Yoga 7x

适用于 Snapdragon X1E Yoga 83ED 定制内核。通过 `bash build.sh` 构建本地签名应用。使用 `bash Tests/check.sh` 运行估算器回归和 Yoga 数据、策略测试。

## 电源管理

- 首次默认「智能」。原版已经保存的定频、风扇、限充预设仅在手动模式启用自动恢复后使用。智能模式使用内核 gov=3 三簇动态调频，允许硬件在空闲时降至 710.4 MHz。保留 90 Hz、输入加速、计算加速、DDR 和温控设置。
- 离电且 GPU 未锁频时，临时取消动画最低档，将翻帧最低档上限设为 3，目标利用率至少 75%。只在供电变化或模式切换时写入并读回。接电、进入睡眠、切换模式或正常退出时还原应用改过且仍由它管理的 GPU 参数。强制退出或系统崩溃可能来不及还原。
- 「仅监控」适合建立基线。「手动」保留原版控制。手动写入的定频、风扇、限充不会随模式切换撤销。手动定频后可在智能卡片点「恢复内核动态调频」切回 gov=3。
- `machdep.x1e_idle` 显示 PSCI 请求和累计错误。0x4 与 0x4000000 是不同的启动参数。应用不写 EFI，不能在运行中切换 PSCI。成功次数不能换算成深睡时长。

## 功耗读数

- `debug.x1e_power` 提供 PLD SYS、三个 CPU 集群、GPU 原始值、USB 输入和输出。首帧建立基准，优先使用时间戳前进的 ms1000，其次 ms100。暂停更新时不会重复使用旧值。
- 整机曲线优先显示 SYS，无有效数据时离电可用电池放电功率。CPU 优先累加三个有效集群，其次 CPU 专用功率接口，最后才用模型。SoC 总功率不作为 CPU。GPU 通道在负载下也曾持续为零，CSV 仅供诊断。
- 在同一画面和亮度下分别选仅监控、智能、仅监控，各采集 5 分钟。选择 CSV 路径后可收起面板。按每秒一个样本计，睡眠或正常退出提前保存。仅比较相同供电状态、相同 PSCI 参数下的有效 SYS 均值，检查 window 和 stamp。USB 输入、SYS 与 CPU 有重叠，不可相加。
- 演示模式 `build/X1EControlBar.app/Contents/MacOS/X1EControlBar --demo --open-window` 使用模拟数据。

---


## 上游 v1.4.0 历史说明（以下为原版功能，安装及运行以本文顶部为准）

**Lenovo Yoga Slim 7x (14Q8X9 / `83ED` · Snapdragon `X1E-78-100`) 原生 macOS 菜单栏电池、散热与 CPU 实时功率控制台**

基于纯 Swift 5 + SwiftUI + AppKit + IOKit + ServiceManagement 构建，零第三方依赖、极低常驻开销，深度协同 `EC63-v3-quiet55` 静音固件曲线与高通 X1E 内核调频/限充接口。

<p align="center">
  <img src="docs/preview-v1.4.0.png" alt="X1EControlBar v1.4.0 现代化仪表盘与 CPU 实时功率曲线" width="420" />
</p>

---

## 核心特性

### 1. 现代化磨砂玻璃仪表盘与独立悬浮窗
- **左键菜单栏图标**：展开原生 `.ultraThinMaterial` 半透明磨砂玻璃 Popover 控制中心；
- **一键弹出置顶悬浮窗**：点击顶栏右上角弹出按钮，切换为可自由拖拽、常驻置顶（`hidesOnDeactivate = false`）的独立小窗，编译或压测时实时盯盘不消失；
- **右键快捷菜单**：保留极速切换情景预设、限充、速冷与复制诊断快照的原生右键菜单；
- **按需发布低开销**：面板和悬浮窗关闭时后台仅做低成本采样入环形缓冲，跳过界面重绘。

### 2. CPU 实时功率与动态曲线
- **双层功率采集引擎（诚实标注来源）**：
  - **硬件优先探测**：自动检测内核 `debug.x1e_cpu_power_mw`，若未来内核提供硬件直出功率则无缝切换并标注 **`硬件实测`**；
  - **X1E-78-100 物理功耗模型**：基于 13 档 OPP（`710.4 ~ 3417.6 MHz`）电压-频率 $V(f)^2 \cdot f \cdot u$ 动态功耗 + TSENS 温度静态漏电模型，结合 `host_processor_info` 12 核真实忙率实时估算，离电时结合电池端实测整机放电功率做物理上界自校验，清晰标注 **`X1E 估算`**；
- **原生 `Canvas` 实时曲线图**：平滑贝塞尔渐变面积曲线（按功率区间自动过渡青蓝 / 琥珀 / 珊瑚红）、末尾脉冲光点、`1分钟 / 5分钟` 时间窗切换、均值/峰值统计、离电整机实测功耗虚线对比、鼠标悬停时间点准星读数以及 `C0 / C1 / C2` 三簇功率与频点分解；
- **菜单栏功率直显**：新增 `含 CPU 功率` 菜单栏显示样式（`电量 · CPU 功率W · 温度 · 风扇`）。

### 3. 完整继承 v1.3.0 电池与 `EC63-quiet55` 协同控温能力
- **PMIC 硬件限充**：一键切换 `65% / 85% / 95% / 100%`（带视觉限充刻度电量条、防 `powerd` 覆写自动二次补写与免密 `sudoers` 支持）；
- **三阶梯智能自适应调频 (`AutoGovernor`)**：默认稳驻 `S0 (1.67 GHz)` 过滤桌面短突刺，高载自动跃升 `S1 (2.52 GHz) → S2 (3.42 GHz)`，负载回落平滑退回，并内置睡眠唤醒 `+1.5s / +4.0s` 双重校频自愈；
- **`EC63-quiet55` 深度协同**：精准展示零噪 `距起转 +X°C` 与 `lv1..lv4` 档位、❄️ **一键速冷至静音停转**（带倒计时进度条）、🔥 **高温自动联动 EC 增风**，休眠与退出自动归还 `0x11` 静音曲线；
- **一键复制完整诊断快照**：包含 CPU 实时功率分解、电池/PMIC 状态、EC 转速/板温/模式与全部内核调校参数。

---

## 快速安装

### 方式一：直接下载 Release 预编译 ARM64 安装包（推荐）
前往本仓库 [Releases](https://github.com/iicto/X1EControlBar/releases) 下载 `X1EControlBar-v1.4.0-arm64.zip`，解压后将 `X1EControlBar.app` 拖入 `/Applications/` 并打开即可。

### 方式二：在 Yoga Slim 7x 本机原生编译
```bash
git clone https://github.com/iicto/X1EControlBar.git
cd X1EControlBar
bash build.sh

# 停止旧版并安装到 /Applications
pkill -x X1EControlBar 2>/dev/null || true
sudo rm -rf /Applications/X1EControlBar.app
sudo cp -a build/X1EControlBar.app /Applications/X1EControlBar.app
open -a /Applications/X1EControlBar.app
```

### 跨架构编译与非 Yoga Mac 演示模式预览
```bash
# 在 Intel Mac 上为 Yoga Slim 7x 交叉编译 ARM64 版本
TARGET_ARCH=arm64 bash build.sh

# 在非 Yoga Mac 上编译并以演示模式预览完整 UI 与实时曲线
BUILD_DIR_OVERRIDE=build-x86_64 bash build.sh
X1E_DEMO_MODE=1 build-x86_64/X1EControlBar.app/Contents/MacOS/X1EControlBar --demo --open-window
```

### 运行 CPU 功耗模型单元测试
```bash
swiftc -O -swift-version 5 \
  Sources/YogaPower.swift \
  Sources/Models.swift \
  Sources/AutoGovernor.swift \
  Sources/CpuPowerEstimator.swift \
  Tests/verify_estimator.swift \
  -o /tmp/test_x1e_estimator && /tmp/test_x1e_estimator
```

---

## 可选：配置电池限充免密 `sudoers`

配置仅放行 4 个固定参数的最小白名单，即可实现一键无感切限充与开机/唤醒自动恢复：

```bash
sudo tee /etc/sudoers.d/x1e-battery-set >/dev/null <<'EOF'
%admin ALL=(root) NOPASSWD: /usr/local/bin/x1e-battery-set 0, /usr/local/bin/x1e-battery-set 65, /usr/local/bin/x1e-battery-set 85, /usr/local/bin/x1e-battery-set 95
EOF
sudo chmod 0440 /etc/sudoers.d/x1e-battery-set
sudo visudo -c -f /etc/sudoers.d/x1e-battery-set
```

---

## 目录结构

```text
X1EControlBar/
├── build.sh                     # 单步编译与自签名脚本（支持 arm64 交叉编译）
├── Resources/Info.plist         # 应用元信息（v1.4.0 / Build 6）
├── Sources/
│   ├── main.swift               # 菜单栏常驻入口、单实例防重与退出还原钩子
│   ├── Models.swift             # 电池/散热/CPU功率模型与 EC63-quiet55 余量算法
│   ├── AutoGovernor.swift       # host_processor_info 12核采样与 S0/S1/S2 自适应状态机
│   ├── CpuPowerEstimator.swift  # 硬件探测 + X1E-78-100 物理功耗模型 + 300s 环形历史
│   ├── SystemBridge.swift       # IOKit 电池遥测、sysctl 读写、限充桥接与诊断导出
│   ├── TelemetryStore.swift     # SwiftUI 响应式状态仓库（按可见性节流刷新）
│   ├── PowerCurveView.swift     # 纯 Canvas 实时功率曲线、悬停读数与三簇分解
│   ├── DashboardView.swift      # 现代化磨砂玻璃控制面板（Popover + 悬浮窗）
│   └── AppController.swift      # 状态栏双交互、悬浮窗管理、速冷与高温联动主控
├── Tests/
│   └── verify_estimator.swift   # 功耗模型单调性、区间校准、离电约束与缓冲单测
└── docs/
    └── preview-v1.4.0.png       # v1.4.0 仪表盘预览图
```
