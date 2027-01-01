import SwiftUI

/// 上网（v3.8.1 彻底重排布局）。
///
/// 对齐无线页 `WifiSettingsView` 架构：
/// - 顶部唯一固定「中继 / 以太网 / 热点共享」浮游胶囊切换条，当前主出口所在页签点缀绿点；
/// - 下方 `TabView(.page)` 支持点击切换与左右滑动，每页 1–2 张一屏尽览卡片，消除双切换器与上下重复字段；
/// - 「已保存网络」与「周边可用 Wi-Fi」长列表拆入独立二级页 `RepeaterNetworkPickerView`，避免把策略卡挤出屏幕；
/// - 全部写入保持 v3.8.0 修复的真实下发与 `forceFreshNetworkRefresh()` 强制刷快照逻辑。
struct UplinkSettingsView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Namespace private var modeIndicator

    @State private var mode: UplinkMode = .repeater
    @State private var seeded = false
    @State private var refreshing = false
    @State private var busy = false
    @State private var errorText: String?

    // ---- 确认浮层状态（全部走 SheetOverlay，绝不用系统 alert） ----
    @State private var pendingDisconnectRepeater = false
    @State private var pendingReconnectConfirm = false
    @State private var pendingDisableWan = false
    @State private var pendingTetherOff = false
    @State private var pendingSwitchToTether = false
    @State private var pendingForgetCurrent: RepeaterSavedNetwork?

    private var info: NetworkInfo { model.network }
    private var rep: RepeaterInfo { info.repeater }

    private var activeMode: UplinkMode? {
        switch info.uplink {
        case .wired: return .wired
        case .repeater: return .repeater
        case .tethering: return .tethering
        case .none: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            modeBar
                .padding(.horizontal, UI.pagePadding)
                .padding(.top, UI.pageTopPadding)
                .padding(.bottom, UI.pagedBarBottomPadding)

            TabView(selection: $mode) {
                wiredPage.tag(UplinkMode.wired)
                repeaterPage.tag(UplinkMode.repeater)
                tetheringPage.tag(UplinkMode.tethering)
                cellularPage.tag(UplinkMode.cellular)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .pagedLeadingBack(isAtLeading: mode == .wired, onFallbackBack: { dismiss() })
        }
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("上网")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refreshNow() }
                } label: {
                    ZStack {
                        Image(systemName: "arrow.clockwise")
                            .opacity((busy || refreshing) ? 0 : 1)
                        ProgressView()
                            .controlSize(.small)
                            .opacity((busy || refreshing) ? 1 : 0)
                    }
                    .frame(width: 22, height: 22)
                }
                .disabled(busy || refreshing)
                .navBarTint()
                .accessibilityLabel("刷新上网状态")
            }
        }
        .onAppear {
            model.pushSecondarySuspend()
            seed()
        }
        .onDisappear {
            model.popSecondarySuspend()
        }
        .overlay { overlays }
    }

    private func seed() {
        guard !seeded else { return }
        seeded = true
        if let active = activeMode { mode = active }
    }

    private func refreshNow() async {
        guard !refreshing, !busy else { return }
        refreshing = true
        await model.forceFreshNetworkRefresh()
        refreshing = false
    }

    // MARK: - 顶部唯一浮游胶囊切换条

    private var modeBar: some View {
        let fillAlpha = BackgroundImageStore.shared.surfaceFillAlpha
        let dark = colorScheme == .dark
        let trayColor = dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.055)
        let activeFill = dark
            ? NetPalette.wan.opacity(0.25)
            : Color.white.opacity(max(0.28, fillAlpha))

        return HStack(spacing: 3) {
            ForEach(UplinkMode.allCases) { item in
                let selected = mode == item
                Button {
                    if mode != item {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            mode = item
                        }
                        errorText = nil
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(item.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if activeMode == item {
                            Circle()
                                .fill(WifiPalette.live)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(selected ? (dark ? NetPalette.wan : Color.primary) : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background {
                        if selected {
                            Capsule()
                                .fill(activeFill)
                                .overlay {
                                    Capsule()
                                        .strokeBorder(dark ? NetPalette.wan.opacity(0.32) : Color.black.opacity(0.06),
                                                      lineWidth: 0.6)
                                }
                                .shadow(color: Color.black.opacity(dark ? 0.18 : 0.05), radius: 3, y: 1)
                                .matchedGeometryEffect(id: "uplinkModePill", in: modeIndicator)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(trayColor, in: Capsule())
    }

    // MARK: - 页签 1：中继（2 张安静卡片一屏尽览）

    private var repeaterPage: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                repeaterHeroCard
                repeaterPolicyCard
                if let errorText { errorCard(errorText) }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var repeaterHeroCard: some View {
        let isMainExit = info.uplink == .repeater
        let tone: Color = {
            if !rep.enabled { return Color.secondary }
            if isMainExit { return WifiPalette.live }
            return rep.connected ? NetPalette.wan : .orange
        }()
        let pill: (String, UplinkPill.Tone) = {
            if !rep.enabled { return ("已停用", .neutral) }
            if isMainExit { return ("主出口", .live) }
            if rep.connected { return ("已连接", .accent) }
            return ("未连接", .warning)
        }()
        let headline: String = {
            if !rep.enabled { return "无线中继已停用" }
            if !rep.ssid.isEmpty { return rep.ssid }
            return "未选择上级网络"
        }()
        let subline: String = {
            if !rep.enabled {
                return rep.ssid.isEmpty ? "开启后可连接周边 Wi-Fi 上网" : "上次连接：\(rep.ssid)"
            }
            guard rep.connected else {
                return rep.ssid.isEmpty ? "请点击下方选择上级 Wi-Fi" : "正在等待连接到「\(rep.ssid)」"
            }
            var parts: [String] = []
            if !rep.band.isEmpty { parts.append(bandLabel(rep.band)) }
            if rep.channel > 0 { parts.append("CH \(rep.channel)") }
            if info.upstreamSignal != 0 {
                parts.append("\(info.upstreamSignal) dBm（\(signalGrade(info.upstreamSignal))）")
            }
            return parts.isEmpty ? "已连入上级无线网络" : parts.joined(separator: " · ")
        }()
        let showMetrics = rep.enabled && (rep.connected || isMainExit)
        let bssidText = rep.currentBSSID.isEmpty ? (rep.bssid.isEmpty ? "—" : rep.bssid) : rep.currentBSSID

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(tone.opacity(0.14))
                        .frame(width: 44, height: 44)
                    Image(systemName: rep.enabled ? "wifi" : "wifi.slash")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(tone)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(headline)
                        .font(.system(size: UI.titleSize, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subline)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                Spacer(minLength: 6)
                UplinkPill(text: pill.0, tone: pill.1)
            }

            if showMetrics {
                CardRule()

                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "IP 地址", value: isMainExit ? emptyDash(info.uplinkIP) : "—")
                    MetricCell(label: "默认网关", value: isMainExit ? emptyDash(info.uplinkGateway) : "—")
                }

                CardRule()

                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "协商速率", value: isMainExit ? emptyDash(info.upstreamRate) : "—")
                    MetricCell(label: "活跃会话", value: (isMainExit && info.connections > 0) ? "\(info.connections)" : "—")
                }

                CardRule()

                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "在线时长",
                               value: (isMainExit && info.uplinkUptime > 0) ? durationLabel(info.uplinkUptime) : "—")
                    MetricCell(label: "BSSID", value: bssidText)
                }

                if isMainExit {
                    if !info.uplinkDNS.isEmpty {
                        CardRule()
                        MetricCell(label: "DNS", value: info.uplinkDNS.prefix(2).joined(separator: "  "))
                    }

                    CardRule()

                    HStack(alignment: .top, spacing: 12) {
                        MetricCell(label: "↓ 累计下载", value: info.wanRxTotal > 0 ? formatBytes(info.wanRxTotal) : "—")
                        MetricCell(label: "↑ 累计上传", value: info.wanTxTotal > 0 ? formatBytes(info.wanTxTotal) : "—")
                    }
                }
            }

            repeaterHeroActions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    @ViewBuilder
    private var repeaterHeroActions: some View {
        let dark = colorScheme == .dark
        if !rep.enabled {
            HStack(spacing: 10) {
                Button {
                    Task { await enableRepeater() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "power")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("开启中继")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(NetPalette.wan, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                NavigationLink {
                    RepeaterNetworkPickerView().ensureContentPopEnabled()
                } label: {
                    actionChipLabel("选择网络", icon: "dot.radiowaves.left.and.right",
                                    foreground: Color.primary,
                                    fill: Color.primary.opacity(dark ? 0.10 : 0.055))
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
        } else if rep.connected {
            HStack(spacing: 10) {
                NavigationLink {
                    RepeaterNetworkPickerView().ensureContentPopEnabled()
                } label: {
                    actionChipLabel("切换网络", icon: "arrow.left.arrow.right",
                                    foreground: NetPalette.wan,
                                    fill: NetPalette.wan.opacity(dark ? 0.17 : 0.10))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                Menu {
                    if !rep.ssid.isEmpty {
                        Button {
                            if linkIsHealthy {
                                pendingReconnectConfirm = true
                            } else {
                                Task { await reconnectNow() }
                            }
                        } label: {
                            Label("重新连接", systemImage: "arrow.clockwise")
                        }

                        Button {
                            pendingForgetCurrent = RepeaterSavedNetwork(
                                ssid: rep.ssid,
                                bssid: rep.bssid.isEmpty ? rep.currentBSSID : rep.bssid,
                                key: rep.key,
                                selected: true
                            )
                        } label: {
                            Label("忽略此网络", systemImage: "trash")
                        }

                        Divider()
                    }

                    Button(role: .destructive) {
                        pendingDisconnectRepeater = true
                    } label: {
                        Label("断开并关闭中继", systemImage: "power")
                    }
                } label: {
                    actionChipLabel("更多操作", icon: "ellipsis",
                                    foreground: Color.primary,
                                    fill: Color.primary.opacity(dark ? 0.10 : 0.055))
                }
                .disabled(busy)
            }
        } else {
            HStack(spacing: 10) {
                NavigationLink {
                    RepeaterNetworkPickerView().ensureContentPopEnabled()
                } label: {
                    actionChipLabel("选择网络", icon: "dot.radiowaves.left.and.right",
                                    foreground: NetPalette.wan,
                                    fill: NetPalette.wan.opacity(dark ? 0.17 : 0.10))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                if !rep.ssid.isEmpty {
                    Button {
                        Task { await reconnectNow() }
                    } label: {
                        actionChipLabel("重新连接", icon: "arrow.clockwise",
                                        foreground: Color.primary,
                                        fill: Color.primary.opacity(dark ? 0.10 : 0.055))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                } else {
                    Button {
                        pendingDisconnectRepeater = true
                    } label: {
                        actionChipLabel("关闭中继", icon: "power",
                                        foreground: Color(red: 0.85, green: 0.25, blue: 0.22),
                                        fill: Color(red: 0.85, green: 0.25, blue: 0.22).opacity(dark ? 0.18 : 0.10))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
        }
    }

    private var repeaterPolicyCard: some View {
        let dark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 13) {
            CardTitle(title: "中继策略", icon: "slider.horizontal.3")

            WifiMetrics(items: [
                WifiMetric(label: "自动切换", value: rep.autoSwitch ? "已开启" : "已关闭"),
                WifiMetric(label: "频段选择", value: rep.lockBand.isEmpty ? "自动" : bandLabel(rep.lockBand)),
                WifiMetric(label: "MAC 模式", value: macModeShortLabel)
            ])

            CardRule()

            WifiMetrics(items: [
                WifiMetric(label: "智能重连", value: rep.smartReconnect ? "已开启" : "已关闭"),
                WifiMetric(label: "启用伪装", value: rep.disguise ? "已开启" : "已关闭"),
                WifiMetric(label: "公共热点认证", value: rep.autoPortal ? "已开启" : "已关闭")
            ])

            NavigationLink {
                RepeaterOptionsView().ensureContentPopEnabled()
            } label: {
                HStack(spacing: 4) {
                    Text("修改中继设置")
                        .font(.system(size: 13.5, weight: .semibold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(NetPalette.wan)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(
                    NetPalette.wan.opacity(dark ? 0.16 : 0.10),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private var macModeShortLabel: String {
        switch rep.macMode {
        case "random": return "随机"
        case "clone": return "克隆"
        case "manual": return "手动"
        default: return "出厂"
        }
    }

    // MARK: - 页签 2：以太网（1 张英雄卡 + 1 条轻量提示条）

    private var wiredPage: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                wiredHeroCard
                WifiTipBanner(
                    text: "插上网线且启用后，以太网优先级高于中继与热点共享，会自动接管上网。",
                    tint: NetPalette.wan
                )
                if let errorText { errorCard(errorText) }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var wiredHeroCard: some View {
        let isMainExit = info.uplink == .wired
        let dark = colorScheme == .dark
        let shownIP = !info.wanLiveIP.isEmpty ? info.wanLiveIP : (isMainExit ? info.uplinkIP : "")
        let shownGW = !info.wanLiveGateway.isEmpty ? info.wanLiveGateway : (isMainExit ? info.uplinkGateway : "")
        let tone: Color = {
            if info.wanDisabled { return Color.secondary }
            if isMainExit { return WifiPalette.live }
            if info.wanUp { return NetPalette.wan }
            return info.wanCable ? .orange : Color.secondary
        }()
        let pill: (String, UplinkPill.Tone) = {
            if info.wanDisabled { return ("已停用", .neutral) }
            if isMainExit { return ("主出口", .live) }
            if info.wanUp { return ("已连接", .accent) }
            return info.wanCable ? ("未联网", .warning) : ("未插网线", .neutral)
        }()
        let subline: String = {
            let portName = info.wanPort?.name ?? "eth0"
            if info.wanDisabled { return "\(portName) · 接口已停用" }
            if info.wanCable {
                return "\(portName) · \(info.bestPortLabel) · \(info.wanProtoLabel)"
            }
            return "\(portName) · 未插网线 · \(info.wanProtoLabel)"
        }()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(tone.opacity(0.14))
                        .frame(width: 44, height: 44)
                    Image(systemName: "cable.connector")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(tone)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("有线以太网")
                        .font(.system(size: UI.titleSize, weight: .semibold))
                    Text(subline)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                Spacer(minLength: 6)
                UplinkPill(text: pill.0, tone: pill.1)
            }

            CardRule()

            HStack(alignment: .top, spacing: 12) {
                MetricCell(label: "物理端口", value: info.wanPort?.name ?? "—")
                MetricCell(label: "协商速率", value: info.bestPortLabel)
            }

            CardRule()

            HStack(alignment: .top, spacing: 12) {
                MetricCell(label: "地址获取", value: info.wanProtoLabel, valueWeight: .semibold)
                MetricCell(label: "接口状态", value: info.wanDisabled ? "已停用" : (info.wanUp ? "已连通" : "已启用"))
            }

            if !shownIP.isEmpty || !shownGW.isEmpty || isMainExit {
                CardRule()
                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "IP 地址", value: emptyDash(shownIP))
                    MetricCell(label: "默认网关", value: emptyDash(shownGW))
                }
            }

            if isMainExit {
                CardRule()
                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "在线时长", value: info.uplinkUptime > 0 ? durationLabel(info.uplinkUptime) : "—")
                    MetricCell(label: "活跃会话", value: info.connections > 0 ? "\(info.connections)" : "—")
                }

                CardRule()
                MetricCell(label: "DNS", value: emptyDash(info.uplinkDNS.prefix(2).joined(separator: "  ")))

                CardRule()
                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "↓ 累计下载", value: info.wanRxTotal > 0 ? formatBytes(info.wanRxTotal) : "—")
                    MetricCell(label: "↑ 累计上传", value: info.wanTxTotal > 0 ? formatBytes(info.wanTxTotal) : "—")
                }
            }

            HStack(spacing: 10) {
                if info.wanDisabled {
                    Button {
                        Task { await toggleEthernet(enabled: true) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "power")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("启用网口")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(NetPalette.wan, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)

                    NavigationLink {
                        EthernetSettingsView().ensureContentPopEnabled()
                    } label: {
                        actionChipLabel("地址设置", icon: "gearshape",
                                        foreground: Color.primary,
                                        fill: Color.primary.opacity(dark ? 0.10 : 0.055))
                    }
                    .buttonStyle(.plain)
                } else {
                    NavigationLink {
                        EthernetSettingsView().ensureContentPopEnabled()
                    } label: {
                        actionChipLabel("地址设置", icon: "gearshape",
                                        foreground: NetPalette.wan,
                                        fill: NetPalette.wan.opacity(dark ? 0.17 : 0.10))
                    }
                    .buttonStyle(.plain)

                    Button {
                        pendingDisableWan = true
                    } label: {
                        let danger = Color(red: 0.85, green: 0.25, blue: 0.22)
                        actionChipLabel("停用网口", icon: "power",
                                        foreground: danger,
                                        fill: danger.opacity(dark ? 0.18 : 0.10))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    // MARK: - 页签 3：热点共享（USB 手机共享）

    private var tetheringPage: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                tetheringHeroCard
                if let errorText { errorCard(errorText) }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    // MARK: - 页签 4：蜂窝网络（4G/5G 网卡）

    private var cellularPage: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                cellularHeroCard
                if let errorText { errorCard(errorText) }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var tetheringHeroCard: some View {
        let isMainExit = info.uplink == .tethering
        let dark = colorScheme == .dark
        let danger = Color(red: 0.85, green: 0.25, blue: 0.22)

        return VStack(alignment: .leading, spacing: 14) {
            if let usb = rep.usbUplink {
                let tone: Color = isMainExit ? WifiPalette.live : (tetherOn ? NetPalette.wan : Color.secondary)
                let pill: (String, UplinkPill.Tone) = isMainExit
                    ? ("主出口", .live)
                    : (usb.connected ? ("待命中", .accent) : ("未连接", .neutral))

                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(tone.opacity(0.14))
                            .frame(width: 44, height: 44)
                        Image(systemName: "personalhotspot")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(tone)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(usb.label)
                            .font(.system(size: UI.titleSize, weight: .semibold))
                            .lineLimit(1)
                        Text(tetherSubtitle(usb))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)
                    UplinkPill(text: pill.0, tone: pill.1)
                }

                CardRule()

                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "USB 接口", value: usb.name)
                    MetricCell(label: "IP 地址", value: emptyDash(usb.ip))
                }

                if isMainExit {
                    CardRule()
                    HStack(alignment: .top, spacing: 12) {
                        MetricCell(label: "默认网关", value: emptyDash(info.uplinkGateway))
                        MetricCell(label: "活跃会话", value: info.connections > 0 ? "\(info.connections)" : "—")
                    }

                    CardRule()
                    HStack(alignment: .top, spacing: 12) {
                        MetricCell(label: "在线时长", value: info.uplinkUptime > 0 ? durationLabel(info.uplinkUptime) : "—")
                        MetricCell(label: "DNS", value: emptyDash(info.uplinkDNS.prefix(2).joined(separator: "  ")))
                    }

                    CardRule()
                    HStack(alignment: .top, spacing: 12) {
                        MetricCell(label: "↓ 累计下载", value: info.wanRxTotal > 0 ? formatBytes(info.wanRxTotal) : "—")
                        MetricCell(label: "↑ 累计上传", value: info.wanTxTotal > 0 ? formatBytes(info.wanTxTotal) : "—")
                    }
                }

                if !tetherOn {
                    Button {
                        Task { await connectTether(usb) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("连接热点共享")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(NetPalette.wan, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                } else if info.uplink == .repeater {
                    HStack(spacing: 10) {
                        Button {
                            pendingSwitchToTether = true
                        } label: {
                            actionChipLabel("切用热点上网", icon: "arrow.right.circle",
                                            foreground: NetPalette.wan,
                                            fill: NetPalette.wan.opacity(dark ? 0.17 : 0.10))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)

                        Button {
                            pendingTetherOff = true
                        } label: {
                            actionChipLabel("断开", icon: "xmark.circle",
                                            foreground: danger,
                                            fill: danger.opacity(dark ? 0.18 : 0.10))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                    }
                } else {
                    Button {
                        pendingTetherOff = true
                    } label: {
                        actionChipLabel("断开热点共享", icon: "xmark.circle",
                                        foreground: danger,
                                        fill: danger.opacity(dark ? 0.18 : 0.10))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            } else {
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(dark ? 0.08 : 0.05))
                            .frame(width: 56, height: 56)
                        Image(systemName: "personalhotspot")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 4) {
                        Text("未检测到热点共享设备")
                            .font(.system(size: 15.5, weight: .semibold))
                        Text("1. 使用数据线将手机连入路由器 USB 接口\n2. 在手机系统设置中开启「USB 网络共享」")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        Task { await refreshNow() }
                    } label: {
                        HStack(spacing: 5) {
                            if refreshing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            Text(refreshing ? "检测中…" : "重新检测")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(NetPalette.wan)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(NetPalette.wan.opacity(dark ? 0.17 : 0.11), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(refreshing || busy)
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func tetherSubtitle(_ usb: UsbUplink) -> String {
        let vendor = [usb.manufacturer, usb.product].filter { !$0.isEmpty }.joined(separator: " ")
        if !vendor.isEmpty { return "\(usb.name) · \(vendor)" }
        return usb.connected ? "\(usb.name) · 已分到地址" : "\(usb.name) · 等待手机开启共享"
    }

    private var cellularHeroCard: some View {
        let dark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 14) {
            if rep.modemPresent {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(NetPalette.wan.opacity(0.14))
                            .frame(width: 44, height: 44)
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(NetPalette.wan)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("蜂窝网络")
                            .font(.system(size: UI.titleSize, weight: .semibold))
                        Text("已检测到蜂窝 Modem 设备")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)
                    UplinkPill(text: "已插入", tone: .accent)
                }

                CardRule()

                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "Modem", value: "已插入")
                    MetricCell(label: "SIM 卡", value: "未读取")
                }

                Text("SIM 卡、APN 与频段信息需由支持蜂窝模块的路由器固件上报。")
                    .font(UI.label())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    Task { await refreshNow() }
                } label: {
                    actionChipLabel(refreshing ? "正在刷新…" : "刷新状态",
                                    icon: "arrow.clockwise",
                                    foreground: NetPalette.wan,
                                    fill: NetPalette.wan.opacity(dark ? 0.17 : 0.10))
                }
                .buttonStyle(.plain)
                .disabled(refreshing || busy)
            } else {
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(dark ? 0.08 : 0.05))
                            .frame(width: 56, height: 56)
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 4) {
                        Text("未检测到蜂窝网卡")
                            .font(.system(size: 15.5, weight: .semibold))
                        Text("插入兼容的 4G / 5G USB 上网卡或启用内置蜂窝模块后，将在此自动识别并显示状态。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        Task { await refreshNow() }
                    } label: {
                        HStack(spacing: 5) {
                            if refreshing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            Text(refreshing ? "检测中…" : "重新检测")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(NetPalette.wan)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(NetPalette.wan.opacity(dark ? 0.17 : 0.11), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(refreshing || busy)
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    // MARK: - 浮层确认

    @ViewBuilder
    private var overlays: some View {
        if pendingDisconnectRepeater {
            SheetOverlay(onDismiss: { pendingDisconnectRepeater = false }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("断开并关闭中继").font(.headline)
                        Text("将断开当前无线中继（\(rep.ssid.isEmpty ? "上级网络" : rep.ssid)）。若插有网线或连着热点共享，路由器会自动切换至其余可用线路。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingDisconnectRepeater = false }
                        SheetOverlayButton(title: "断开中继", tint: .red) {
                            Task { await performDisconnectRepeater() }
                        }
                    }
                }
            }
        }

        if pendingReconnectConfirm {
            SheetOverlay(onDismiss: { pendingReconnectConfirm = false }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("重新连接中继").font(.headline)
                        Text("将向「\(rep.ssid)」重新发起握手，重连期间中继链路会中断约 10–15 秒。是否继续？")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingReconnectConfirm = false }
                        SheetOverlayButton(title: "立即重连", tint: .blue) {
                            pendingReconnectConfirm = false
                            Task { await reconnectNow() }
                        }
                    }
                }
            }
        }

        if pendingDisableWan {
            SheetOverlay(onDismiss: { pendingDisableWan = false }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("停用以太网口").font(.headline)
                        Text("将停用 WAN 有线接口（\(info.wanPort?.name ?? "eth0")）。如果有线是当前唯一联网方式，路由器将暂无法访问外网；中继与热点共享不受影响。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingDisableWan = false }
                        SheetOverlayButton(title: "停用", tint: .red) {
                            pendingDisableWan = false
                            Task { await toggleEthernet(enabled: false) }
                        }
                    }
                }
            }
        }

        if pendingTetherOff {
            SheetOverlay(onDismiss: { pendingTetherOff = false }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("断开热点共享").font(.headline)
                        Text("断开后手机网络不再共享给路由器，数据线无需拔出，随时可重新连接。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingTetherOff = false }
                        SheetOverlayButton(title: "断开", tint: .red) {
                            Task { await disconnectTether() }
                        }
                    }
                }
            }
        }

        if pendingSwitchToTether {
            SheetOverlay(onDismiss: { pendingSwitchToTether = false }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("切走热点共享上网").font(.headline)
                        Text("中继优先级高于手机热点。确定断开中继，让路由器直接通过热点共享上网吗？")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingSwitchToTether = false }
                        SheetOverlayButton(title: "切换", tint: .blue) {
                            pendingSwitchToTether = false
                            Task { await performDisconnectRepeater() }
                        }
                    }
                }
            }
        }

        if let victim = pendingForgetCurrent {
            SheetOverlay(onDismiss: { pendingForgetCurrent = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("忽略此网络").font(.headline)
                        Text("路由器会删除「\(victim.ssid)」的已保存凭据，之后重新连接需要再次输入密码。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingForgetCurrent = nil }
                        SheetOverlayButton(title: "忽略", tint: .red) {
                            Task { await forgetCurrent(victim) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 通用显示工具

    private var tetherOn: Bool {
        info.uplink == .tethering || (rep.usbUplink?.connected ?? false)
    }

    private var linkIsHealthy: Bool { rep.connected && info.uplinkOK }

    private func emptyDash(_ text: String) -> String { text.isEmpty ? "—" : text }

    private func bandLabel(_ raw: String) -> String {
        switch raw {
        case "2g": return "2.4G"
        case "5g": return "5G"
        case "6g": return "6G"
        default: return raw
        }
    }

    private func signalGrade(_ dbm: Int) -> String {
        if dbm >= -55 { return "强" }
        if dbm >= -70 { return "中" }
        return "弱"
    }

    private func durationLabel(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(minutes) 分钟"
    }

    private func actionChipLabel(_ title: String, icon: String,
                                 foreground: Color, fill: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity)
        .frame(height: 42)
        .background(fill, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func errorCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { errorText = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22).opacity(0.7))
                    .padding(2)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.85, green: 0.25, blue: 0.22).opacity(0.08))
        }
    }

    // MARK: - 写操作

    private func enableRepeater() async {
        guard !busy else { return }
        busy = true
        errorText = nil
        if let problem = await model.applyRepeaterOptions(autoSwitch: rep.autoSwitch,
                                                          lockBand: rep.lockBand,
                                                          smartReconnect: rep.smartReconnect,
                                                          enabled: true) {
            busy = false
            errorText = problem
            return
        }
        guard !rep.ssid.isEmpty else {
            busy = false
            model.notice = Notice(kind: .info, title: "中继已开启", detail: "请点击「选择网络」接入上级 Wi-Fi")
            await model.forceFreshNetworkRefresh()
            return
        }
        let problem = await model.applyRepeaterNetwork(ssid: rep.ssid,
                                                       key: rep.key,
                                                       bssid: rep.bssid,
                                                       disguise: rep.disguise,
                                                       autoPortal: rep.autoPortal)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "中继已开启", detail: rep.ssid)
            await model.forceFreshNetworkRefresh()
            return
        }
        errorText = problem
    }

    private func reconnectNow() async {
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.applyRepeaterNetwork(ssid: rep.ssid,
                                                       key: rep.key,
                                                       bssid: rep.bssid,
                                                       disguise: rep.disguise,
                                                       autoPortal: rep.autoPortal)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "已重新连接", detail: rep.ssid)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await model.forceFreshNetworkRefresh()
            return
        }
        errorText = problem
    }

    private func performDisconnectRepeater() async {
        pendingDisconnectRepeater = false
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.disconnectRepeater()
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "中继已断开并关闭", detail: rep.ssid)
            await model.forceFreshNetworkRefresh()
            return
        }
        errorText = problem
    }

    private func forgetCurrent(_ item: RepeaterSavedNetwork) async {
        pendingForgetCurrent = nil
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.forgetRepeaterNetwork(ssid: item.ssid, bssid: item.bssid)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "已忽略", detail: item.ssid)
            await model.forceFreshNetworkRefresh()
            return
        }
        errorText = problem
    }

    private func toggleEthernet(enabled: Bool) async {
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.setEthernetEnabled(enabled)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok,
                                  title: enabled ? "以太网口已启用" : "以太网口已停用",
                                  detail: info.wanPort?.name ?? "wan")
            await model.forceFreshNetworkRefresh()
            return
        }
        errorText = problem
    }

    private func connectTether(_ usb: UsbUplink) async {
        guard !busy else { return }
        busy = true
        errorText = nil
        let outcome = await model.connectTethering(usb.name)
        busy = false
        if let problem = outcome.error {
            errorText = problem
            return
        }
        model.notice = Notice(kind: .ok, title: "已连接热点共享",
                              detail: outcome.note ?? usb.label)
        await model.forceFreshNetworkRefresh()
        if model.network.uplink == .repeater {
            model.notice = Notice(kind: .info, title: "已连通，当前出口仍在中继",
                                  detail: "中继优先级高于手机热点，点击「切用热点上网」即可直接切走。")
        }
    }

    private func disconnectTether() async {
        pendingTetherOff = false
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.disconnectTethering()
        busy = false
        if let problem {
            errorText = problem
            return
        }
        model.notice = Notice(kind: .ok, title: "已断开热点共享", detail: "不会再自动接管")
        await model.forceFreshNetworkRefresh()
    }
}

// MARK: - 独立选网二级页（已保存网络 + 周边扫描）

private struct RepeaterNetworkPickerView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var surveys: [RepeaterSurvey] = []
    @State private var scanning = false
    @State private var busy = false
    @State private var errorText: String?

    @State private var pendingForget: RepeaterSavedNetwork?
    @State private var pendingJoin: RepeaterSurvey?
    @State private var joinKey = ""
    @State private var joinReveal = false

    private var rep: RepeaterInfo { model.network.repeater }
    private var info: NetworkInfo { model.network }

    private var otherSaved: [RepeaterSavedNetwork] {
        rep.saved.filter { item in
            guard !item.ssid.isEmpty else { return false }
            return !isSameAccessPoint(ssid: item.ssid, bssid: item.bssid)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                if !otherSaved.isEmpty {
                    savedNetworksCard
                }
                nearbyWifiCard
                if let errorText {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
                        Text(errorText)
                            .font(.system(size: 13))
                            .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(red: 0.85, green: 0.25, blue: 0.22).opacity(0.08))
                    )
                }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("选择上级网络")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if scanning || busy {
                    ProgressView().controlSize(.small)
                } else {
                    Button("扫描") {
                        Task { await scan() }
                    }
                    .navBarTint()
                }
            }
        }
        .task {
            if surveys.isEmpty {
                await scan()
            }
        }
        .overlay { pickerOverlays }
    }

    private var savedNetworksCard: some View {
        CardPanel("已保存网络", icon: "bookmark",
                  trailing: "\(otherSaved.count) 个") {
            ForEach(Array(otherSaved.enumerated()), id: \.element.id) { index, item in
                if index > 0 { CardRule() }
                HStack(spacing: 8) {
                    Button {
                        Task { await switchTo(item) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "wifi")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.ssid)
                                    .font(UI.row())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if !item.bssid.isEmpty {
                                    Text(item.bssid)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                            }
                            Spacer(minLength: 8)
                            Text("连接")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(NetPalette.wan)
                        }
                        .padding(.vertical, UI.rowPadding)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)

                    Button {
                        pendingForget = item
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.tertiary)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel("忽略 \(item.ssid)")
                }
            }
        }
    }

    private var nearbyWifiCard: some View {
        CardPanel("周边可用 Wi-Fi", icon: "dot.radiowaves.left.and.right",
                  trailing: scanning ? "扫描中…" : (surveys.isEmpty ? "" : "\(surveys.count) 个")) {
            if scanning && surveys.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在扫描周边无线网络…")
                        .font(UI.row())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 14)
            } else if surveys.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("暂无扫描结果")
                        .font(UI.row())
                    Text("请点击右上角「扫描」刷新周边热点列表。")
                        .font(UI.label())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)
            } else {
                ForEach(Array(surveys.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { CardRule() }
                    Button {
                        Task { await pick(item) }
                    } label: {
                        surveyRow(item)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
        }
    }

    private func surveyRow(_ item: RepeaterSurvey) -> some View {
        let current = isSameAccessPoint(ssid: item.ssid, bssid: item.bssid)
        return HStack(spacing: 10) {
            Image(systemName: current ? "wifi" : (item.secured ? "lock.fill" : "wifi"))
                .font(.system(size: 12))
                .foregroundStyle(current ? WifiPalette.live : Color.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.ssid)
                    .font(UI.row())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(item.bandLabel) · CH \(item.channel)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if current {
                Text("已连接")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(WifiPalette.live)
            } else {
                Text(item.signal != 0 ? "\(item.signal) dBm · \(signalGrade(item.signal))" : "—")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, UI.rowPadding)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var pickerOverlays: some View {
        if let victim = pendingForget {
            SheetOverlay(onDismiss: { pendingForget = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("忽略此网络").font(.headline)
                        Text("路由器会删除「\(victim.ssid)」的已保存凭据，之后重新连接需要再次输入密码。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingForget = nil }
                        SheetOverlayButton(title: "忽略", tint: .red) {
                            Task { await forget(victim) }
                        }
                    }
                }
            }
        }

        if let target = pendingJoin {
            SheetOverlay(onDismiss: { pendingJoin = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("加入「\(target.ssid)」").font(.headline)
                        HStack(spacing: 8) {
                            Group {
                                if joinReveal {
                                    TextField("密码", text: $joinKey)
                                } else {
                                    SecureField("密码", text: $joinKey)
                                }
                            }
                            .font(.system(size: 15))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.join)
                            .onSubmit { Task { await join(target) } }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background {
                                AdaptiveFill(shape: RoundedRectangle(cornerRadius: 10, style: .continuous),
                                             color: Color(.tertiarySystemFill))
                            }
                            Button { joinReveal.toggle() } label: {
                                Image(systemName: joinReveal ? "eye.slash" : "eye")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingJoin = nil }
                        SheetOverlayButton(title: "连接", tint: .blue) {
                            Task { await join(target) }
                        }
                    }
                }
            }
        }
    }

    private func isSameAccessPoint(ssid: String, bssid: String) -> Bool {
        guard !ssid.isEmpty, ssid == rep.ssid, rep.connected else { return false }
        let tuned = rep.currentBSSID.isEmpty ? rep.bssid : rep.currentBSSID
        guard !tuned.isEmpty, !bssid.isEmpty else { return true }
        return bssid.caseInsensitiveCompare(tuned) == .orderedSame
    }

    private func signalGrade(_ dbm: Int) -> String {
        if dbm >= -55 { return "强" }
        if dbm >= -70 { return "中" }
        return "弱"
    }

    private func scan() async {
        guard !scanning else { return }
        scanning = true
        surveys = await model.loadRepeaterSurveys()
        scanning = false
    }

    private func pick(_ item: RepeaterSurvey) async {
        if isSameAccessPoint(ssid: item.ssid, bssid: item.bssid) {
            errorText = "「\(item.ssid)」就是当前正在使用的网络。"
            return
        }
        if let saved = rep.saved.first(where: { $0.ssid == item.ssid && !$0.key.isEmpty }) {
            let merged = RepeaterSavedNetwork(ssid: item.ssid, bssid: item.bssid, key: saved.key, selected: false)
            await switchTo(merged, band: item.band)
            return
        }
        joinKey = ""
        joinReveal = false
        if !item.secured {
            await join(item)
            return
        }
        pendingJoin = item
    }

    private func join(_ item: RepeaterSurvey) async {
        pendingJoin = nil
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.applyRepeaterNetwork(ssid: item.ssid,
                                                       key: joinKey,
                                                       bssid: item.bssid,
                                                       disguise: rep.disguise,
                                                       autoPortal: rep.autoPortal,
                                                       band: item.band.isEmpty ? nil : item.band)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "已连接",
                                  detail: item.bandLabel.isEmpty ? item.ssid : "\(item.ssid) · \(item.bandLabel)")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await model.forceFreshNetworkRefresh()
            dismiss()
            return
        }
        errorText = problem
    }

    private func switchTo(_ item: RepeaterSavedNetwork, band: String? = nil) async {
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.applyRepeaterNetwork(ssid: item.ssid,
                                                       key: item.key,
                                                       bssid: item.bssid,
                                                       disguise: rep.disguise,
                                                       autoPortal: rep.autoPortal,
                                                       band: band)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "已切换", detail: item.ssid)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await model.forceFreshNetworkRefresh()
            dismiss()
            return
        }
        errorText = problem
    }

    private func forget(_ item: RepeaterSavedNetwork) async {
        pendingForget = nil
        guard !busy else { return }
        busy = true
        errorText = nil
        let problem = await model.forgetRepeaterNetwork(ssid: item.ssid, bssid: item.bssid)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "已忽略", detail: item.ssid)
            await model.forceFreshNetworkRefresh()
            return
        }
        errorText = problem
    }
}

private struct UplinkPill: View {
    enum Tone { case neutral, accent, live, warning }
    let text: String
    var tone: Tone = .neutral

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let color: Color = {
            switch tone {
            case .neutral: return Color.secondary
            case .accent: return NetPalette.wan
            case .live: return WifiPalette.liveInk
            case .warning: return Color.orange
            }
        }()
        let bg: Color = {
            switch tone {
            case .neutral: return Color.primary.opacity(dark ? 0.10 : 0.06)
            case .accent: return NetPalette.wan.opacity(dark ? 0.18 : 0.10)
            case .live: return WifiPalette.live.opacity(dark ? 0.18 : 0.12)
            case .warning: return Color.orange.opacity(dark ? 0.18 : 0.12)
            }
        }()

        return HStack(spacing: 4.5) {
            if tone == .live {
                Circle()
                    .fill(WifiPalette.live)
                    .frame(width: 5.5, height: 5.5)
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(bg, in: Capsule())
    }
}
