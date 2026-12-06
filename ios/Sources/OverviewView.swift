import SwiftUI

struct OverviewView: View {
    @Environment(AppModel.self) private var model: AppModel
    /// 闪存卡的轨道色 / 图例点色要分深浅两档，所以这一页也得读主题。
    @Environment(\.colorScheme) private var colorScheme
    /// 风扇控制页（点「风扇」那块打开，见 hardwareSection）。
    /// v1.28.28 起是 push 进来的独立页面，不再是半屏面板。
    @State private var showFanControl = false
    /// 手动刷新的进行中标记。只用来把右上角按钮换成转圈 + 拦住连点，
    /// 不参与数据逻辑（数据真伪一律以 model 为准）。
    @State private var refreshing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                // 这里原来是 LazyVStack。卡片一共就 7 张，懒加载省不下什么，
                // 但滑到底部继续往上拖时，LazyVStack 会按估算高度补内容、松手再按真实高度
                // 收回，于是「松手跳一下」。换成 VStack 后高度一次算清，不会再跳。
                VStack(spacing: UI.cardSpacing) {
                    header
                    ForEach(model.visibleModules) { module in
                        moduleView(module)
                    }
                }
                .padding(.horizontal, UI.pagePadding)
                // 顶部距、底距与全部根页、二级页共享 DesignSystem 统一常量
                .padding(.top, UI.pageTopPadding)
                .padding(.bottom, UI.pageBottomPadding)
                // 滚动手感（见 ScrollTuning.swift，v2.1.18 起）：保留橡皮筋回弹，
                // 只把「内容不到一屏也允许下拉」关掉——那正是「一下弹回去」的来源。
                // 挂在 VStack 的 background 上，不占布局，父链能直接找到滚动视图。
                .background(ScrollBounceTuning())
            }
            // 和上面那句是同一件事的声明式写法（iOS 16.4+）：内容不足一屏时不回弹。
            .scrollBounceBehavior(.basedOnSize)
            // 顶部「滚动边缘效果」（iOS 26）：内容滚到状态栏下面时由系统糊一层，
            // 标题就不会压在时间和信号上。v2.1.16 曾用 `.scrollEdgeEffectHidden(true, for: .top)`
            // 把它关掉（当时以为它能治下拉跳，其实不能），后果是概览页的「概览」直接叠在 15:41 上。
            // v2.1.19 换回显式 `.soft`：锁定用户截图里那种柔和模糊，别用 automatic（随上下文变）。
            .scrollEdgeEffectStyle(.soft, for: .top)
            // 本页内的控件（开关、进度条）仍然走蓝 tint：底栏为了变黑在 MainTabs 上挂了
            // `.tint(.primary)`，那是往下传的环境值，不补一句本页控件会跟着变黑。
            // ⚠️ 这一句**救不到 sheet / push 出来的页面**（v2.1.17 实测：模块设置、离线设备、
            // 订阅编辑、切换连接那几页的开关照样是黑的），那些页面的开关必须各自显式 `.tint(.blue)`。
            .tint(.blue)
            // v2.4.4：背景层必须挂在本页的视图树里。以前只挂在 RootView 的 ZStack 最底层，
            // 被原生 TabView / NavigationStack 那层不透明的系统容器整个盖住——图存进去了、
            // 开关也是开的，页面却一点都看不到。挂在这里才在容器之上、卡片之下。
            .background { AppBackground() }
            // v2.3.3：标题和刷新钮搬进导航栏，**导航栏必须一直显示**——
            // 根页和二级页的顶部安全区一样大，push/pop 才没有可变的量（详见 Glass.swift 的 `pageChrome`）。
            .pageChrome("概览") {
                // 刷新期间按钮原地换成转圈（尺寸不变，避免标题行左右跳），
                // 同时拦掉连点——连点会让 SSH 串行队列里排满采集任务，
                // 表现就是「点了好几下才动一下」。
                if refreshing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 38, height: 38)
                } else {
                    HeaderButton("arrow.triangle.2.circlepath") {
                        Task { await refresh() }
                    }
                }
            }
            // 这里曾经有 `.refreshable`（下拉刷新），v2.1.13 删掉。
            // 和代理页 v2.1.8 同一个根因：导航栏被 `.toolbar(.hidden)` 藏掉之后，
            // 系统的刷新控件没有导航栏可依附，顶部 inset 只能自己估——下拉时整页内容
            // 被推下去约 60pt、松手再弹回，手感就是「卡住又跳一下」。
            // 更糟的是它一下拉就触发一整轮 SSH 采集（`/traffic` 是流式接口，至少一秒才吐第一行），
            // 采集回来又是一次全页重排，正好撞在手指还在拖的那几帧上。
            // 刷新入口保留在导航栏右上角那颗按钮（v2.3.3 起由 `pageChrome` 挂上去），功能不缺。
            .navigationDestination(isPresented: $showFanControl) {
                // v2.1.16 起二级页**不再** `.toolbar(.hidden, for: .tabBar)`。
                // 之前藏掉底栏，返回时系统要把它重新显示，那一下动画在 iOS 26 的玻璃底栏上
                // 看着就是「闪出来」。让底栏一直存在，就没有出现动画可闪了。
                // 内容不会被压住：滚动视图会自动让出底栏的安全区（以前那句注释是误判）。
                FanControlView()
            }
        }
    }

    /// 右上角刷新按钮的动作：只负责「转圈 + 防连点」。
    /// 采集逻辑全在 `model.manualRefresh()` 里，别在这儿另开一条采集路径。
    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        await model.manualRefresh()
        refreshing = false
    }

    private var header: some View {
        HStack(spacing: 12) {
            RouterGlyph(size: 36)
            VStack(alignment: .leading, spacing: 3) {
                LoadedSwap(loaded: model.infoLoaded) {
                    Text(model.routerInfo.model.isEmpty ? "OpenWrt" : model.routerInfo.model)
                        .font(UI.title())
                } placeholder: {
                    SkeletonBar(width: 112, height: 15)
                        .frame(height: 21, alignment: .leading)
                }
                HStack(spacing: 5) {
                    Circle().fill(model.connected ? .green : .orange)
                        .frame(width: 7, height: 7)
                    Text(model.status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func moduleView(_ module: OverviewModule) -> some View {
        switch module {
        case .speed:
            moduleCard(module) { speedContent }
        case .hardware:
            moduleCard(module) { hardwareContent }
        case .flash:
            moduleCard(module) { flashContent }
        case .devices:
            moduleCard(module) { devicesContent }
        case .system:
            moduleCard(module) { systemContent }
        }
    }

    /// 卡片：和另外三个根页共用 `CardPanel`（v3.3.0，v3.3.1 找回图标与主色标题）。
    ///
    /// 原来是 `Label(module.title, systemImage:)` 17pt 黑字 + 图标、圆角 22、内边距 14，
    /// 设置/代理是 15pt + 蓝图标 + 圆角 18，网络是 13pt 灰字——四页四套。
    /// v3.3.0 统一时把图标丢了、标题压成 13pt 灰字（用户 2026-11-19 指出主次颠倒），
    /// v3.3.1 起改走共用的 16pt 半粗主色标题 + 蓝图标（`CardTitle`），圆角/间距仍统一。
    private func moduleCard<Content: View>(
        _ module: OverviewModule,
        @ViewBuilder content: () -> Content
    ) -> some View {
        CardPanel(module.title, icon: module.icon) { content() }
    }

    private var speedContent: some View {
        VStack(spacing: 10) {
            HStack {
                speedValue("下载", value: formatSpeed(model.stats.download),
                           color: .blue, icon: "arrow.down.circle.fill",
                           loading: !model.statsLoaded)
                CardVerticalRule()
                    .frame(height: 34)
                speedValue("上传", value: formatSpeed(model.stats.upload),
                           color: .purple, icon: "arrow.up.circle.fill",
                           loading: !model.statsLoaded)
            }
            SpeedSparkline(points: model.history)
            LoadedSwap(loaded: model.statsLoaded) {
                HStack {
                    Text("本次会话 ↓ \(formatBytes(model.stats.sessionDownload))")
                    Spacer()
                    Text("↑ \(formatBytes(model.stats.sessionUpload))")
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            } placeholder: {
                HStack {
                    SkeletonBar(width: 96, height: 10)
                    Spacer()
                    SkeletonBar(width: 64, height: 10)
                }
                .frame(height: 14, alignment: .leading)
            }
        }
    }

    /// 一格速率。`loading` 时数值位置画一根同高的占位条——
    /// 首帧不写「0 B/s」：那是假的，数据一到会整个跳一下。
    private func speedValue(_ label: String, value: String,
                            color: Color, icon: String,
                            loading: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(label, systemImage: icon)
                .font(UI.tileTitle())
                .foregroundStyle(color)
            LoadedSwap(loaded: !loading) {
                Text(value)
                    .font(.system(size: UI.heroSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
            } placeholder: {
                SkeletonBar(width: 88, height: 20, radius: 7)
                    // 22pt 半粗数字的行高约 27，占位条撑住这一格，卡片不会先矮后高。
                    .frame(height: 27, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var flashContent: some View {
        let info = model.flashInfo
        return LoadedSwap(loaded: model.flashLoaded) {
            if info.hasData {
                VStack(alignment: .leading, spacing: 12) {
                    // 对齐官方 FlashCard：双段环形图展示系统（只读固件/内核）+ 应用（可写分区）+ 可用，
                    // 总容量取自路由器真实硬件容量，中心展示总占用率与总容量。
                    HStack(alignment: .center, spacing: 16) {
                        FlashRingGauge(info: info, track: flashTrack, warningTone: flashTone(info.usedFraction))

                        VStack(spacing: 12) {
                            flashDetailRow(
                                "系统",
                                bytes: info.systemUsed,
                                fraction: info.systemFraction,
                                color: .blue
                            )
                            flashDetailRow(
                                "应用",
                                bytes: info.appUsed,
                                fraction: info.appFraction,
                                color: .teal
                            )
                            flashDetailRow(
                                "可用",
                                bytes: info.available,
                                fraction: info.availableFraction,
                                color: flashTrackDot
                            )
                        }
                    }

                    if info.usedFraction >= 0.9 {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text(info.usedFraction >= 0.97
                                 ? "闪存已接近写满，建议清理日志或卸载不用的插件"
                                 : "闪存空间偏紧，建议清理日志或卸载不用的插件")
                                .font(.system(size: 11))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(flashTone(info.usedFraction))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // 问过一次但真的读不到（少见）：给一句确定的结论，别一直转。
                Text("读不到闪存容量")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 104, alignment: .leading)
            }
        } placeholder: {
            flashSkeleton
        }
    }

    /// 闪存卡的占位：左边一个空环、右边三行灰条，和真实内容的骨架高度一致。
    private var flashSkeleton: some View {
        HStack(alignment: .center, spacing: 16) {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: 11)
                .frame(width: 104, height: 104)

            VStack(spacing: 12) {
                flashSkeletonRow(labelWidth: 28, valueWidth: 88)
                flashSkeletonRow(labelWidth: 28, valueWidth: 88)
                flashSkeletonRow(labelWidth: 28, valueWidth: 88)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .leading)
    }

    /// 一行「圆点 + 左标签 + 右数值」的占位，与 `flashDetailRow` 高度对齐。
    private func flashSkeletonRow(labelWidth: CGFloat, valueWidth: CGFloat) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(Color.primary.opacity(0.07))
                .frame(width: 8, height: 8)
            SkeletonBar(width: labelWidth, height: 11)
            Spacer(minLength: 6)
            SkeletonBar(width: valueWidth, height: 14)
        }
        .frame(height: 18)
    }

    /// 闪存分段明细行：色点 → 名称 → 容量数字 + 占比。
    private func flashDetailRow(
        _ title: String,
        bytes: UInt64,
        fraction: Double,
        color: Color
    ) -> some View {
        let pct = Int((fraction * 100).rounded())
        return HStack(spacing: 7) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)

            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(formatFlashBytes(bytes))
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text("\(pct)%")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 30, alignment: .trailing)
            }
        }
    }

    /// 闪存圆环的轨道：中性灰。
    ///
    /// 它同时是「剩余」的那一段，所以必须和图例的灰点对上；
    /// CPU / 内存那两个环没有图例要对应，轨道继续跟着主色走（RingGauge 里 track 传 nil）。
    private var flashTrack: Color {
        colorScheme == .dark ? Color(.systemGray4) : Color(.systemGray5)
    }

    /// 「剩余」的色点：比轨道深一档。
    /// 8pt 的小圆点面积只有轨道的一小截，用轨道的颜色会淡到看不见，
    /// 这是缩小面积后的视觉补偿，不是另起一套颜色。
    private var flashTrackDot: Color {
        colorScheme == .dark ? Color(.systemGray3) : Color(.systemGray4)
    }

    /// 占用低于 90% 用蓝色，90% 起转橙，97% 起转红——和进度条、百分比同一套颜色。
    private func flashTone(_ used: Double) -> Color {
        if used >= 0.97 { return .red }
        if used >= 0.90 { return .orange }
        return .blue
    }

    /// 硬件状态的「两块」：上一排是 CPU 和内存的圆环，
    /// 下一排是温度和风扇的读数格——CPU / 内存本来就是同一块板子上的硬件，
    /// 分成两张卡反而要多一次标题和一圈留白。
    /// 圆环放上面：它是这组里读数最重的两块，第一眼先看到占用率；
    /// 温度和风扇更像「环境量」，压在一排小格子里刚好。
    private var hardwareContent: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                HardwareGauge(
                    title: "CPU",
                    icon: "cpu",
                    // 以前是橙色，和「温度 · 温热」那一档（55~70°C）撞色：
                    // 同一张卡里两块橙，看着像同一个指标。CPU 用主色蓝，
                    // 温度那三档（青/橙/红）就只剩温度自己在用。
                    accent: .blue,
                    percent: model.stats.cpu,
                    note: model.routerInfo.cpuCores > 0
                        ? "\(model.routerInfo.cpuCores) 核" : "-- 核",
                    detail: String(
                        format: "负载 %.2f / %.2f / %.2f",
                        model.stats.load,
                        model.stats.load5,
                        model.stats.load15
                    ),
                    loading: !model.statsLoaded,
                    noteLoading: !model.statsLoaded || !model.infoLoaded
                )
                HardwareGauge(
                    title: "内存",
                    icon: "memorychip",
                    accent: .indigo,
                    percent: model.memoryFraction * 100,
                    note: "可用 \(formatBytes(Double(max(0, model.stats.memoryTotal - model.stats.memoryUsed))))",
                    detail: "\(formatBytes(Double(model.stats.memoryUsed))) / \(formatBytes(Double(model.stats.memoryTotal)))",
                    loading: !model.statsLoaded
                )
            }

            HStack(spacing: 12) {
                hardwareTile(
                    icon: temperatureIcon,
                    title: "温度",
                    value: model.stats.temperature.map { String(format: "%.1f", $0) } ?? "无传感器",
                    unit: model.stats.temperature == nil ? nil : "°C",
                    color: temperatureTone,
                    badge: temperatureBadge,
                    loading: !model.sensorsLoaded
                )
                // 风扇这张可以点开控制面板（gl-fanctrl）。图标静态，不再跟着转速旋转：
                // 一块指甲盖大的图标每秒转半圈，除了抢滚动帧、让眼睛一直瞟到它，
                // 并没有多给出任何信息——转速本来就已经写在旁边了。
                Button {
                    showFanControl = true
                } label: {
                    hardwareTile(
                        icon: "fanblades",
                        title: "风扇",
                        value: model.stats.fanRPM.map { String(format: "%.0f", $0) } ?? "无传感器",
                        unit: model.stats.fanRPM == nil ? nil : "RPM",
                        color: fanTone,
                        badge: fanBadge,
                        showsChevron: true,
                        loading: !model.sensorsLoaded
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("风扇 \(model.stats.fanRPM.map { String(format: "%.0f 转", $0) } ?? "无传感器")，点按调整")
            }
        }
    }

    // 温度计图标跟着读数走（低/中/高三档），风扇只换颜色：一眼能看出「凉/热」「静止/高速」，
    // 不用先读数字。

    private var temperatureIcon: String {
        guard let t = model.stats.temperature else { return "thermometer.medium" }
        if t >= 70 { return "thermometer.high" }
        if t <= 40 { return "thermometer.low" }
        return "thermometer.medium"
    }

    private var temperatureTone: Color {
        guard let t = model.stats.temperature else { return Color(.systemGray) }
        if t >= 70 { return .red }
        if t >= 55 { return .orange }
        return .teal
    }

    private var temperatureBadge: String? {
        guard let t = model.stats.temperature else { return nil }
        if t >= 70 { return "偏高" }
        if t >= 55 { return "温热" }
        return nil
    }

    // 档位只看 PWM 占比（`cooling_device` 的 cur_state / max_state），不再看 rpm。
    //
    // 以前写死 1200 / 2400 rpm 两档，各机型对不上：满转 2000 转的机器永远进不了
    // 「高速」，满转 5000 转的机器刚到一半就已经「高速」了。占比是跟机型无关的。
    // 三个阈值走 33% / 66%，和风扇页那份 `pwmPercent` 是同一份数据。
    private var fanTone: Color {
        guard let pwm = model.stats.fanPWM, pwm > 0 else { return Color(.systemGray) }
        if pwm >= 66 { return .orange }
        if pwm >= 33 { return .blue }
        return .mint
    }

    private var fanBadge: String? {
        // 读不到 cooling_device 就干脆不显示档位——宁可少一格信息，
        // 也不要拿 rpm 猜一个会骗人的「中速」。
        guard let pwm = model.stats.fanPWM else { return nil }
        if pwm <= 0 { return "静止" }
        if pwm >= 66 { return "高速" }
        if pwm >= 33 { return "中速" }
        return "低速"
    }

    /// 数值与单位**必须分开两段字号**（v3.3.6）。
    ///
    /// 以前是「数字 + 空格 + RPM」塞进同一个 `Text`，再挂 `minimumScaleFactor(0.75)`：
    /// 三位数的 `952 RPM` 放得下、原样画，四位数的 `1180 RPM` 差几 pt 就被整体缩到 0.75，
    /// 于是用户看到「三位数和四位数字体不一样」（2026-11-23）。数字是主角，不该为了
    /// 让单位挤进来而缩；单位本来就可以小一号。
    /// 现在数字 15pt 恒不缩放、单位 11pt 灰字，两种位数完全同字号；两格再拉成等宽，
    /// 数值区宽度固定，以后不管几位都不会再变。
    private func hardwareTile(icon: String, title: String, value: String,
                              unit: String? = nil,
                              color: Color, badge: String? = nil,
                              showsChevron: Bool = false,
                              loading: Bool = false) -> some View {
        let tileColor = loading ? Color.secondary : color
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(loading ? Color.primary.opacity(0.07) : color.opacity(0.18))
                    .frame(width: 36, height: 36)

                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(tileColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(UI.tileTitle())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if !loading, let badge {
                        Text(badge)
                            .font(UI.badge())
                            .foregroundStyle(color)
                    }
                }
                // 首帧不写「无传感器」：那会被读成「这台机器没有这个传感器」，
                // 而真实情况只是「还没问到」。占位条读到之后才平滑换入结论。
                LoadedSwap(loaded: !loading) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(value)
                            .font(.system(size: 15, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                        if let unit {
                            Text(unit)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } placeholder: {
                    SkeletonBar(width: 54, height: 13)
                        .frame(height: 18, alignment: .leading)
                }
            }

            Spacer(minLength: 0)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        // 两格拉成等宽（v3.3.6）：宽度由容器均分，不再随「952 / 1180」的位数伸缩，
        // 这也是字体不再被压缩的前提之一。
        .frame(maxWidth: .infinity, alignment: .leading)
        .faintTile(radius: 12)
    }

    // MARK: - 连接设备（v2.9.0 重设计）

    /// 概览只放「结论 + 前三台」，完整名单与所有编辑都在网络页。
    ///
    /// 数据只有一个来源（`model.network.clients`，官方 `gl-clients`）——
    /// 以前这里读 DHCP 租约，和网络页的台数、名字都对不上（用户 2026-11-15 反馈）。
    ///
    /// **v2.9.0 版式重做**（用户：「太丑了，重新设计布局和显示」）：
    /// 原来是一个浅底小方块（数字 + 「查看全部」）下面接三条设备，方块套在卡片里，
    /// 变成「卡里套卡」；三行设备又没有收口。现在拆成三段：
    ///   ① 顶部一行结论：大数字 + 台在线 + 离线标签 + 右边「无线 n / 有线 n」彩点胶囊；
    ///   ② 三条设备：图标圆底 → 名字 / 地址·接入 → 实时速率，行间用细线分；
    ///   ③ 底部一行「查看全部 + 总台数 + ›」，把整段收住。
    /// 切到网络页并**落到「设备」卡**（v3.3.3）。
    ///
    /// 以前只写 `tabRequest = 2`，切是切了，可网络页停在最上面（拓扑图），
    /// 用户还得自己往下滚——「查看全部」等于只换了个标签。
    /// `focus` 为空就停在设备卡顶部；传 `NetClient.id` 就把那一行滚到屏幕中间。
    private func openClients(_ focus: String? = nil) {
        model.networkFocus = focus.map { "client:" + $0 } ?? "clients"
        model.tabRequest = 2
    }

    private var devicesContent: some View {
        let clients = model.network.clients
        let online = clients.filter(\.online)
        let offline = clients.count - online.count
        let preview = Array(online.prefix(3))

        // 首帧不写「0 台在线 / —」：设备名单要从 `gl-clients` 拿，
        // 冷启动那一两秒报 0 台，数据一到整段三行设备「长出来」，下面的卡跟着往下跳。
        return LoadedSwap(loaded: model.network.loaded) {
            VStack(spacing: 0) {
                Button { openClients() } label: {
                    HStack(alignment: .center, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("\(online.count)")
                                .font(.system(size: 22, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                            Text("台在线")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }

                        if offline > 0 {
                            Text("\(offline) 台离线")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background { Capsule().fill(Color(.systemGray5)) }
                        }

                        Spacer(minLength: 8)
                        accessPills(online)
                    }
                    .padding(.bottom, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if clients.isEmpty {
                    CardRule()
                    Text("—")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                } else {
                    if !preview.isEmpty {
                        CardRule()
                        ForEach(preview) { client in
                            if client.id != preview.first?.id { CardRule() }
                            Button { openClients(client.id) } label: { deviceRow(client) }
                                .buttonStyle(.plain)
                        }
                    }

                    CardRule()
                    Button { openClients() } label: {
                        HStack(spacing: 5) {
                            Text("查看全部")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color(.systemBlue))
                            Spacer(minLength: 6)
                            Text("\(clients.count) 台")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(.secondaryLabel))
                                .monospacedDigit()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(.tertiaryLabel))
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        } placeholder: {
            devicesSkeleton
        }
    }

    /// 设备卡的占位：顶行结论 + 共享三行设备 + 底部入口，和真实内容同一副骨架。
    private var devicesSkeleton: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                SkeletonBar(width: 28, height: 20, radius: 6)
                SkeletonBar(width: 46, height: 12)
                Spacer(minLength: 8)
                SkeletonBar(width: 92, height: 18, radius: 9)
            }
            .frame(height: 26)
            .padding(.bottom, 10)

            CardRule()

            ClientRowSkeleton(count: 3, showChevron: false)

            CardRule()

            HStack(spacing: 5) {
                SkeletonBar(width: 54, height: 12)
                Spacer(minLength: 6)
                SkeletonBar(width: 36, height: 11)
            }
            .frame(height: 16)
            .padding(.vertical, 10)
        }
    }


    /// 顶部右侧的两枚彩点胶囊：无线几台、有线几台。
    /// 只报「有人的那一路」，都为空就不占位。
    private func accessPills(_ online: [NetClient]) -> some View {
        let wifi = online.filter { !$0.wired }.count
        let wired = online.filter(\.wired).count
        return HStack(spacing: 5) {
            if wifi > 0 { accessPill("无线", wifi, NetPalette.wifi) }
            if wired > 0 { accessPill("有线", wired, NetPalette.wired) }
        }
    }

    private func accessPill(_ title: String, _ count: Int, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
            Text("\(title) \(count)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background { Capsule().fill(color.opacity(0.10)) }
    }

    /// 概览里的一台设备：圆角方底图标 + 名称 + 「地址 · 接入」，右边速率与累计流量。
    ///
    /// 行里不放箭头——整段底部那一行才是入口，逐行加箭头会到处是尖角。
    /// 右侧与网络页「设备」用同一个 `ClientMetricColumn`，两页数字才对得上，
    /// 副标题也换成了同一个 `ClientDetailLine`（去掉设备类型、长度规整）。
    /// 图标容器同样是 `ClientBadgeIcon`，两页同一套尺寸。
    private func deviceRow(_ client: NetClient) -> some View {
        let tint = client.blocked
            ? Color(red: 0.85, green: 0.25, blue: 0.22)
            : (client.wired ? NetPalette.wired : NetPalette.wifi)
        return HStack(spacing: 10) {
            ClientBadgeIcon(client: client, tint: tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(client.displayName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                ClientDetailLine(client: client)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ClientMetricColumn(client: client)
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }

    private var systemContent: some View {
        let rows: [(String, String)] = [
            ("主机名", model.routerInfo.hostname.isEmpty ? "--" : model.routerInfo.hostname),
            ("型号", model.routerInfo.model.isEmpty ? "--" : model.routerInfo.model),
            ("架构", model.routerInfo.architecture.isEmpty ? "--" : model.routerInfo.architecture),
            ("固件", model.routerInfo.firmware.isEmpty ? "--" : model.routerInfo.firmware),
            ("内核", model.routerInfo.kernel.isEmpty ? "--" : model.routerInfo.kernel),
            ("运行时间", formatUptime(model.stats.uptime)),
            ("负载", String(format: "%.2f", model.stats.load))
        ]
        // 整张系统信息卡一次平滑淡入，避免前 5 行后 2 行分批闪烁。
        let ready = model.infoLoaded && model.statsLoaded

        return LoadedSwap(loaded: ready) {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { CardRule() }
                    InfoRow(label: row.0, value: row.1)
                }
            }
        } placeholder: {
            VStack(spacing: 0) {
                ForEach(0..<rows.count, id: \.self) { index in
                    if index > 0 { CardRule() }
                    HStack {
                        SkeletonBar(width: 48, height: 12)
                        Spacer()
                        SkeletonBar(width: index == 4 ? 124 : 92, height: 12)
                    }
                    .frame(height: 18)
                    .padding(.vertical, 9)
                }
            }
        }
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    var color: Color = .primary

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .font(UI.row())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(UI.row())
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 9)
    }
}

/// 速度曲线（v3.8.15 重构）。
///
/// 保持纯 `Canvas` + `.drawingGroup()` 低耗电特性（不引入 Swift Charts）：
/// - 纵轴采用 1024 进制整洁档位上限 + 4 KB/s 底噪下限，避免小波动导致缩放剧烈抖动；
/// - 曲线采用 Fritsch-Carlson 单调三次埃尔米特样条插值，顺滑且绝不过冲穿底或越顶；
/// - 刻度与等待文案留在 `Canvas` 外部 `ZStack`，避免 `.drawingGroup()` 糊字。
private struct SpeedSparkline: View {
    let points: [HistoryPoint]
    @Environment(\.colorScheme) private var colorScheme

    private let chartHeight: CGFloat = 104
    private let topInset: CGFloat = 10
    private let bottomInset: CGFloat = 8
    private let rightInset: CGFloat = 6

    /// 计算整洁的纵轴上限：留约 15% 顶部缓冲，底噪下限 4 KB/s，按 1024 进制档位向上取整。
    private var scaleCeiling: Double {
        let rawMax = points.map { max($0.download, $0.upload) }.max() ?? 0
        let target = max(rawMax * 1.15, 4096.0)
        let steps: [Double] = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1024]
        var unitBase = 1024.0
        for _ in 0..<5 {
            for factor in steps {
                let candidate = factor * unitBase
                if candidate >= target {
                    return candidate
                }
            }
            unitBase *= 1024.0
        }
        return target
    }

    var body: some View {
        let ceiling = scaleCeiling
        let hasSeries = points.count >= 2
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let plotHeight = chartHeight - topInset - bottomInset

        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                guard size.width > 1, size.height > 1 else { return }
                let usableHeight = max(1, size.height - topInset - bottomInset)
                let bottomY = size.height - bottomInset
                let midY = topInset + usableHeight * 0.5
                let gridColor = Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07)

                // 三条参考线：顶线 / 中线（虚线）/ 底线
                for (index, yPos) in [topInset, midY, bottomY].enumerated() {
                    var ref = Path()
                    ref.move(to: CGPoint(x: 0, y: yPos))
                    ref.addLine(to: CGPoint(x: size.width, y: yPos))
                    let style = index == 2
                        ? StrokeStyle(lineWidth: 0.6)
                        : StrokeStyle(lineWidth: 0.6, dash: [3, 3])
                    context.stroke(ref, with: .color(gridColor), style: style)
                }

                guard hasSeries else { return }

                let plotWidth = max(1, size.width - rightInset)
                let slots = max(points.count - 1, 12)

                func coords(_ extract: (HistoryPoint) -> Double) -> [CGPoint] {
                    points.enumerated().map { idx, pt in
                        let slotIdx = slots - (points.count - 1 - idx)
                        let x = CGFloat(slotIdx) / CGFloat(slots) * plotWidth
                        let ratio = max(0, min(1, extract(pt) / ceiling))
                        let y = bottomY - CGFloat(ratio) * usableHeight
                        return CGPoint(x: x, y: y)
                    }
                }

                let downloadPts = coords { $0.download }
                let uploadPts = coords { $0.upload }
                let downloadPath = Self.monotoneSmoothPath(points: downloadPts)
                let uploadPath = Self.monotoneSmoothPath(points: uploadPts)

                // 下载填充：三段柔和垂直渐变
                if let first = downloadPts.first, let last = downloadPts.last {
                    var dlArea = downloadPath
                    dlArea.addLine(to: CGPoint(x: last.x, y: bottomY))
                    dlArea.addLine(to: CGPoint(x: first.x, y: bottomY))
                    dlArea.closeSubpath()
                    let topAlpha = colorScheme == .dark ? 0.26 : 0.20
                    context.fill(dlArea, with: .linearGradient(
                        Gradient(stops: [
                            .init(color: Color.blue.opacity(topAlpha), location: 0),
                            .init(color: Color.blue.opacity(0.07), location: 0.55),
                            .init(color: Color.blue.opacity(0), location: 1)
                        ]),
                        startPoint: CGPoint(x: 0, y: topInset),
                        endPoint: CGPoint(x: 0, y: bottomY)
                    ))
                }

                // 上传填充：克制双段渐变
                if let first = uploadPts.first, let last = uploadPts.last {
                    var ulArea = uploadPath
                    ulArea.addLine(to: CGPoint(x: last.x, y: bottomY))
                    ulArea.addLine(to: CGPoint(x: first.x, y: bottomY))
                    ulArea.closeSubpath()
                    let ulAlpha = colorScheme == .dark ? 0.15 : 0.11
                    context.fill(ulArea, with: .linearGradient(
                        Gradient(colors: [Color.purple.opacity(ulAlpha), Color.purple.opacity(0)]),
                        startPoint: CGPoint(x: 0, y: topInset),
                        endPoint: CGPoint(x: 0, y: bottomY)
                    ))
                }

                context.stroke(
                    downloadPath,
                    with: .color(Color.blue),
                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                )
                context.stroke(
                    uploadPath,
                    with: .color(Color.purple),
                    style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round)
                )

                // 右端最新采样点的外晕圈 + 实心亮点
                for (ptOpt, dotColor) in [(uploadPts.last, Color.purple), (downloadPts.last, Color.blue)] {
                    guard let pt = ptOpt else { continue }
                    let haloRect = CGRect(x: pt.x - 5.5, y: pt.y - 5.5, width: 11, height: 11)
                    context.fill(Path(ellipseIn: haloRect), with: .color(dotColor.opacity(0.22)))
                    let dotRect = CGRect(x: pt.x - 2.75, y: pt.y - 2.75, width: 5.5, height: 5.5)
                    context.fill(Path(ellipseIn: dotRect), with: .color(dotColor))
                    let coreRect = CGRect(x: pt.x - 1.0, y: pt.y - 1.0, width: 2.0, height: 2.0)
                    context.fill(Path(ellipseIn: coreRect), with: .color(Color.white.opacity(0.65)))
                }
            }
            .drawingGroup()

            if hasSeries {
                Group {
                    Text(formatSpeed(ceiling))
                        .padding(.top, 2)
                    Text(formatSpeed(ceiling / 2))
                        .padding(.top, max(topInset + plotHeight * 0.5 - 12, 16))
                }
                .font(.system(size: 9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Color.secondary.opacity(0.75))
                .padding(.leading, 8)
                .allowsHitTesting(false)
            } else {
                Text("等待速率采样…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: chartHeight)
        .background {
            shape.fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.025))
        }
        .overlay {
            shape.strokeBorder(
                Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05),
                lineWidth: 0.5
            )
        }
        .clipShape(shape)
        .accessibilityHidden(true)
    }

    /// Fritsch-Carlson 单调三次埃尔米特样条，确保严格过采样点且无过冲。
    private static func monotoneSmoothPath(points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        let n = points.count
        if n == 2 {
            path.addLine(to: points[1])
            return path
        }
        guard n > 2 else { return path }

        var dx = [CGFloat](repeating: 0, count: n - 1)
        var d = [CGFloat](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let deltaX = points[i + 1].x - points[i].x
            dx[i] = deltaX
            d[i] = abs(deltaX) > 1e-6 ? (points[i + 1].y - points[i].y) / deltaX : 0
        }

        var m = [CGFloat](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) {
            if d[i - 1] * d[i] <= 0 {
                m[i] = 0
            } else {
                m[i] = (d[i - 1] + d[i]) * 0.5
            }
        }

        for i in 0..<(n - 1) {
            if abs(d[i]) < 1e-9 {
                m[i] = 0
                m[i + 1] = 0
            } else {
                let alpha = m[i] / d[i]
                let beta = m[i + 1] / d[i]
                let r = hypot(alpha, beta)
                if r > 3 {
                    let tau = 3.0 / r
                    m[i] = tau * alpha * d[i]
                    m[i + 1] = tau * beta * d[i]
                }
            }
        }

        for i in 0..<(n - 1) {
            let h = dx[i]
            if abs(h) < 1e-6 {
                path.addLine(to: points[i + 1])
                continue
            }
            let third = h / 3.0
            let c1 = CGPoint(x: points[i].x + third, y: points[i].y + m[i] * third)
            let c2 = CGPoint(x: points[i + 1].x - third, y: points[i + 1].y - m[i + 1] * third)
            path.addCurve(to: points[i + 1], control1: c1, control2: c2)
        }
        return path
    }
}

/// CPU / 内存的小圆环块：**白底 + separator 细边**（v1.28.27 起，原来是 5% 主色淡底）。
/// 上面一行是图标底板 + 名称 + 右上角小字，下面是圆环和一行明细。
/// 底色改白之后，颜色只剩三处在说话：圆环的轨道与弧、图标底板、右上角那行小字。
private struct HardwareGauge: View {
    let title: String
    let icon: String
    let accent: Color
    let percent: Double
    let note: String
    let detail: String
    /// 首帧占位：右上角「8 核」和底下那行负载先不显示数字。
    var loading: Bool = false
    /// 右上角补充说明的独立占位控制（默认与 `loading` 一致）。
    var noteLoading: Bool? = nil

    private var isNoteLoading: Bool {
        noteLoading ?? loading
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(accent.opacity(0.20))
                        .frame(width: 22, height: 22)
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(accent)
                }

                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)

                Spacer(minLength: 4)

                LoadedSwap(loaded: !isNoteLoading, alignment: .trailing) {
                    Text(note)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                } placeholder: {
                    SkeletonBar(width: 28, height: 9)
                        .frame(height: 12, alignment: .trailing)
                }
            }

            RingGauge(percent: percent, accent: accent, diameter: 88, lineWidth: 10,
                      loading: loading)

            LoadedSwap(loaded: !loading, alignment: .center) {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } placeholder: {
                SkeletonBar(width: 86, height: 9)
                    .frame(height: 12, alignment: .center)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .faintTile(radius: 12)
    }
}

private struct RingGauge: View {
    let percent: Double
    let accent: Color
    var diameter: CGFloat = 112
    var caption: String = "占用"
    var lineWidth: CGFloat = 12
    /// 轨道色。不传就跟着主色走（同一支色的淡版）。
    /// 闪存那一环传中性灰——它的轨道就是「剩余」那一段，得和图例的灰点对上。
    var track: Color? = nil
    /// 首帧占位：只画轨道，中间写「--」。弧线不画——画成 0% 是在说
    /// 「占用率就是 0」，而真实情况是「还没采到」。
    var loading: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    private var value: Double {
        guard percent.isFinite else { return 0 }
        return max(0, min(100, percent))
    }

    var body: some View {
        ZStack {
            // 轨道默认跟着主色走：原来是一条中性灰，和彩色弧线拼在一起像两种风格。
            //
            // 深色下要单独提一档不透明度（v1.28.27）：格子底从「16% 主色淡底」换成中性深灰
            // （#2C2C2E）之后，13% 的主色轨道压上去几乎看不出，圆环就只剩孤零零一段弧，
            // 连「进度到哪儿」都读不出来。34% 是试出来的——能看见轨道，又不至于和弧线抢。
            //
            // v1.28.30 起闪存那一环例外：它有图例要对应，轨道由 track 传进来（中性灰），
            // 不再跟着主色。CPU / 内存两个环照旧。
            Circle()
                .stroke(track ?? accent.opacity(colorScheme == .dark ? 0.34 : 0.13),
                        lineWidth: lineWidth)

            if !loading {
                Circle()
                    .trim(from: 0, to: value / 100)
                    .stroke(
                        accent,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }

            VStack(spacing: 1) {
                Text(loading ? "--" : String(format: "%.0f%%", value))
                    .font(.system(size: diameter * 0.24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(loading ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(caption)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

/// 闪存双段环形图：底轨代表可用空间，第一段蓝色代表系统占用（只读固件/内核），
/// 第二段青色代表应用占用（可写分区）；中心展示总占用率与总容量。
private struct FlashRingGauge: View {
    let info: FlashInfo
    let track: Color
    let warningTone: Color

    var body: some View {
        let sysEnd = max(0, min(1, info.systemFraction))
        let appEnd = max(sysEnd, min(1, sysEnd + info.appFraction))
        let pct = Int((info.usedFraction * 100).rounded())

        ZStack {
            Circle()
                .stroke(track, lineWidth: 11)

            if sysEnd > 0 {
                Circle()
                    .trim(from: 0, to: sysEnd)
                    .stroke(
                        Color.blue,
                        style: StrokeStyle(lineWidth: 11, lineCap: .butt)
                    )
                    .rotationEffect(.degrees(-90))
            }

            if appEnd > sysEnd {
                Circle()
                    .trim(from: sysEnd, to: appEnd)
                    .stroke(
                        Color.teal,
                        style: StrokeStyle(lineWidth: 11, lineCap: .butt)
                    )
                    .rotationEffect(.degrees(-90))
            }

            VStack(spacing: 2) {
                Text("\(pct)%")
                    .font(.system(size: 21, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(info.usedFraction >= 0.90 ? warningTone : Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text("共 \(formatFlashBytes(info.total))")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 12)
        }
        .frame(width: 104, height: 104)
    }
}

// v3.3.0：旧的 `cardStyle()` 别名已无人调用，随统一卡面一起删掉。
// 卡片一律走 `CardPanel` / `cardSurface()`（见 DesignSystem.swift）。
