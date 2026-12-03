import SwiftUI

/// 上网（v3.8.0 全面理顺与重做）。
///
/// 严格对齐路由器真实的 `kmwan` 多线架构（以太网 wan / 中继 wwan / 热点共享 tethering 各自独立）：
/// - 顶部「当前出口」卡一并展示三路状态条，一眼分清主出口、待命与已停用；
/// - 中继页签：「断开中继」走 `repeater disconnect + disabled=1`，绝不误锁以太网；重连提示可确认直连；
///   已保存网络支持直接切换或忽略；扫描列表切同名不同频段时同步传入 `bssid` 与 `band`；
/// - 以太网页签：独立控制 `network.wan.disabled`（解除历史锁死）与以太网口启停，插线状态下配置立刻生效；
/// - 热点共享页签：已连通但仍走中继时提供一键「断开中继并切用热点」捷径；
/// - 全部写入均调用 `forceFreshNetworkRefresh()` 丢弃慢档缓存，确保回显真实。
struct UplinkSettingsView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(BackgroundImageStore.onKey) private var bgOn = false
    @AppStorage(BackgroundImageStore.opacityKey) private var bgOpacity = 0.6
    @Namespace private var modeIndicator

    @State private var mode: UplinkMode = .repeater
    @State private var seeded = false
    @State private var refreshing = false

    // ---- 周边 Wi-Fi ----
    @State private var surveys: [RepeaterSurvey] = []
    @State private var scanning = false

    @State private var busy = false
    @State private var errorText: String?

    // ---- 确认浮层状态（全部走 SheetOverlay，绝不用系统 alert） ----
    @State private var pendingDisconnectRepeater = false
    @State private var pendingReconnectConfirm = false
    @State private var pendingDisableWan = false
    @State private var pendingTetherOff = false
    @State private var pendingSwitchToTether = false
    @State private var pendingForget: RepeaterSavedNetwork?
    @State private var pendingJoin: RepeaterSurvey?
    @State private var joinKey = ""
    @State private var joinReveal = false

    private var info: NetworkInfo { model.network }
    private var rep: RepeaterInfo { info.repeater }

    private var activeMode: UplinkMode? {
        switch info.uplink {
        case .repeater: return .repeater
        case .wired: return .wired
        case .tethering: return .cellular
        case .none: return nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                statusCard
                modeBar
                switch mode {
                case .repeater: repeaterPanel
                case .wired: wiredPanel
                case .cellular: cellularPanel
                }
                if let errorText { errorCard(errorText) }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, 12)
            .padding(.bottom, 44)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("上网")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if busy || refreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await refreshNow() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .navBarTint()
                    .accessibilityLabel("刷新上网状态")
                }
            }
        }
        .onAppear(perform: seed)
        .overlay { overlays }
    }

    private func refreshNow() async {
        guard !refreshing, !busy else { return }
        refreshing = true
        await model.forceFreshNetworkRefresh()
        refreshing = false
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

    // MARK: - 状态卡与三线总览

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(stateColor.opacity(0.14))
                        .frame(width: 44, height: 44)
                    Image(systemName: uplinkIcon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(stateColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(statusTitle)
                            .font(.system(size: UI.titleSize, weight: .semibold))
                        if info.uplinkOK { StatusTag(text: stateShort, color: stateColor) }
                    }
                    Text(statusSubline)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 0)
            }

            if info.uplinkOK {
                Text(trafficLine)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.top, 6)

                CardRule().padding(.top, 10)
                metricRow(("IP 地址", emptyDash(info.uplinkIP), nil),
                          ("网关", emptyDash(info.uplinkGateway), nil))
                CardRule()
                if info.uplink == .repeater {
                    metricRow(("信号", signalText, nil),
                              ("在线时长", info.uplinkUptime > 0 ? durationLabel(info.uplinkUptime) : "—", nil))
                } else {
                    metricRow(("在线时长", info.uplinkUptime > 0 ? durationLabel(info.uplinkUptime) : "—", nil))
                }
                CardRule()
                metricRow(("DNS", emptyDash(info.uplinkDNS.prefix(2).joined(separator: "  ")), nil))
            }

            CardRule().padding(.top, info.uplinkOK ? 0 : 12)
            linesOverviewStrip
                .padding(.top, 10)
        }
        .cardSurface()
    }

    /// 底部三线路速览条（以太网 / 中继 / 热点），点按可切到对应详情页签。
    private var linesOverviewStrip: some View {
        let wiredState: (String, Color) = {
            if info.uplink == .wired { return ("主出口", WifiPalette.live) }
            if info.wanDisabled { return ("已停用", Color(.systemGray3)) }
            if info.wanUp { return ("待命", NetPalette.wan) }
            return (info.wanCable ? "未拿地址" : "未插线", Color(.systemGray3))
        }()

        let repState: (String, Color) = {
            if info.uplink == .repeater { return ("主出口", WifiPalette.live) }
            if !rep.enabled { return ("已停用", Color(.systemGray3)) }
            if rep.connected { return ("待命", NetPalette.wan) }
            return ("未连接", Color(.systemGray3))
        }()

        let tetherState: (String, Color) = {
            if info.uplink == .tethering { return ("主出口", WifiPalette.live) }
            if tetherOn { return ("待命", NetPalette.wan) }
            return (rep.usbUplink != nil ? "未连接" : "未插入", Color(.systemGray3))
        }()

        return HStack(spacing: 8) {
            lineBadge(title: "以太网", status: wiredState.0, dot: wiredState.1, target: .wired)
            lineBadge(title: "中继", status: repState.0, dot: repState.1, target: .repeater)
            lineBadge(title: rep.modemPresent ? "蜂窝" : "热点",
                      status: tetherState.0, dot: tetherState.1, target: .cellular)
        }
    }

    private func lineBadge(title: String, status: String, dot: Color, target: UplinkMode) -> some View {
        let selected = mode == target
        let dark = colorScheme == .dark
        return Button {
            withAnimation(.easeInOut(duration: 0.16)) { mode = target }
            errorText = nil
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(dot)
                        .frame(width: 6, height: 6)
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                }
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                Color.primary.opacity(selected ? (dark ? 0.11 : 0.065) : (dark ? 0.05 : 0.03)),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private var trafficLine: String {
        var parts: [String] = []
        if !info.uplinkInterface.isEmpty { parts.append(info.uplinkInterface) }
        if info.connections > 0 { parts.append("\(info.connections) 会话") }
        if info.wanRxTotal > 0 { parts.append("↓ \(formatBytes(info.wanRxTotal))") }
        if info.wanTxTotal > 0 { parts.append("↑ \(formatBytes(info.wanTxTotal))") }
        return parts.joined(separator: " · ")
    }

    private var statusTitle: String {
        switch info.uplink {
        case .repeater: return "中继上网"
        case .wired: return "有线上网"
        case .tethering: return "热点共享上网"
        case .none: return "未联网"
        }
    }

    private var statusSubline: String {
        switch info.uplink {
        case .repeater:
            var parts: [String] = []
            if !info.upstreamSSID.isEmpty { parts.append(info.upstreamSSID) }
            if !rep.band.isEmpty { parts.append(bandLabel(rep.band)) }
            if rep.channel > 0 { parts.append("CH \(rep.channel)") }
            parts.append(info.protoLabel)
            return parts.joined(separator: " · ")
        case .wired:
            var parts = [info.protoLabel, info.bestPortLabel]
            if !info.wanCable { parts[0] = "未插网线" }
            return parts.joined(separator: " · ")
        case .tethering:
            var parts: [String] = []
            if let usb = rep.usbUplink, !usb.label.isEmpty { parts.append(usb.label) }
            if let usb = rep.usbUplink, !usb.name.isEmpty { parts.append(usb.name) }
            parts.append(info.protoLabel)
            return parts.joined(separator: " · ")
        case .none:
            return "当前没有活跃的外网出口"
        }
    }

    private var uplinkIcon: String {
        switch info.uplink {
        case .repeater: return "wifi"
        case .wired: return "cable.connector"
        case .tethering: return "personalhotspot"
        case .none: return "wifi.slash"
        }
    }

    private var stateColor: Color { info.uplinkOK ? NetPalette.wan : Color.secondary }

    private var stateShort: String {
        switch info.uplink {
        case .repeater: return rep.connected ? "已连接" : "已启用"
        case .wired, .tethering: return "已连接"
        case .none: return "未联网"
        }
    }

    private var otherSaved: [RepeaterSavedNetwork] {
        rep.saved.filter { item in
            guard !item.ssid.isEmpty else { return false }
            return !isSameAccessPoint(ssid: item.ssid, bssid: item.bssid)
        }
    }

    private var linkIsHealthy: Bool { rep.connected && info.uplinkOK }

    private func isCurrentNetwork(_ ssid: String) -> Bool {
        !ssid.isEmpty && ssid == rep.ssid && rep.connected
    }

    private func isSameAccessPoint(ssid: String, bssid: String) -> Bool {
        guard isCurrentNetwork(ssid) else { return false }
        let tuned = rep.currentBSSID.isEmpty ? rep.bssid : rep.currentBSSID
        guard !tuned.isEmpty, !bssid.isEmpty else { return true }
        return bssid.caseInsensitiveCompare(tuned) == .orderedSame
    }

    private var signalText: String {
        guard info.upstreamSignal != 0 else { return "—" }
        return "\(info.upstreamSignal) dBm · \(signalGrade(info.upstreamSignal))"
    }

    private func signalGrade(_ dbm: Int) -> String {
        if dbm >= -55 { return "强" }
        if dbm >= -70 { return "中" }
        return "弱"
    }

    // MARK: - 浮游胶囊方式切换条

    private var modeBar: some View {
        let fillAlpha = SurfaceAlpha.fill(on: bgOn, value: bgOpacity)
        let dark = colorScheme == .dark
        let trayColor = dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.055)
        let activeFill = dark
            ? NetPalette.wan.opacity(0.25)
            : Color.white.opacity(max(0.28, fillAlpha))

        return HStack(spacing: 3) {
            ForEach(UplinkMode.allCases) { item in
                let selected = mode == item
                let title = (item == .cellular && !rep.modemPresent) ? "热点共享" : item.title
                Button {
                    if mode != item {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            mode = item
                        }
                        errorText = nil
                    }
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: item == .cellular && !rep.modemPresent ? "personalhotspot" : item.icon)
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(title)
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

    // MARK: - 中继面板

    @ViewBuilder
    private var repeaterPanel: some View {
        if !rep.enabled {
            disabledCard
        } else {
            currentNetworkCard
        }
        otherNetworksCard
        optionsEntry
    }

    private var disabledCard: some View {
        CardPanel("中继已停用", icon: "wifi.slash") {
            Text(rep.ssid.isEmpty ? "开启中继后，可以从下方已保存列表或扫描周边 Wi-Fi 接入上级网络。"
                                  : "开启后会重新连接上次的上级网络「\(rep.ssid)」。")
                .font(UI.row())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            primaryButton("开启中继", icon: "power") {
                Task { await enableRepeater() }
            }
            .padding(.top, 12)
            .padding(.bottom, 4)
        }
    }

    private var currentNetworkCard: some View {
        CardPanel("当前网络", icon: "wifi",
                  trailing: rep.connected ? "已连接" : (rep.ssid.isEmpty ? "未选择" : "未连接")) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(rep.ssid.isEmpty ? "尚未连接网络" : rep.ssid)
                    .font(UI.title())
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if rep.connected, info.upstreamSignal != 0 {
                    Text("\(info.upstreamSignal) dBm")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.top, 2)

            if rep.connected || !rep.ssid.isEmpty {
                CardRule().padding(.top, 10)
                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "频段", value: rep.band.isEmpty ? "—" : bandLabel(rep.band))
                    MetricCell(label: "信道", value: rep.channel > 0 ? "CH \(rep.channel)" : "—")
                }
                .padding(.vertical, UI.rowPadding)

                CardRule()
                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "BSSID",
                               value: rep.currentBSSID.isEmpty ? (rep.bssid.isEmpty ? "—" : rep.bssid)
                                                               : rep.currentBSSID)
                    MetricCell(label: "MAC 模式", value: macSummaryText)
                }
                .padding(.vertical, UI.rowPadding)

                if !rep.ssid.isEmpty {
                    CardRule()
                    Button {
                        if linkIsHealthy {
                            pendingReconnectConfirm = true
                        } else {
                            Task { await reconnectNow() }
                        }
                    } label: {
                        actionRow("重新连接", icon: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)

                    CardRule()
                    Button {
                        pendingForget = RepeaterSavedNetwork(
                            ssid: rep.ssid,
                            bssid: rep.bssid.isEmpty ? rep.currentBSSID : rep.bssid,
                            key: rep.key,
                            selected: true
                        )
                    } label: {
                        actionRow("忽略此网络", icon: "trash",
                                  tint: Color(red: 0.85, green: 0.25, blue: 0.22))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }

            CardRule()
            Button {
                pendingDisconnectRepeater = true
            } label: {
                actionRow("断开并关闭中继", icon: "power",
                          tint: Color(red: 0.85, green: 0.25, blue: 0.22))
            }
            .buttonStyle(.plain)
            .disabled(busy)
        }
    }

    private var macSummaryText: String {
        var tags: [String] = []
        switch rep.macMode {
        case "random": tags.append("随机")
        case "clone": tags.append("克隆")
        case "manual": tags.append("手动")
        default: tags.append("出厂")
        }
        if rep.disguise { tags.append("伪装") }
        return tags.joined(separator: " · ")
    }

    private var otherNetworksCard: some View {
        CardPanel("其他网络", icon: "dot.radiowaves.left.and.right",
                  trailing: otherSaved.isEmpty ? "" : "\(otherSaved.count) 个已保存") {
            ForEach(Array(otherSaved.enumerated()), id: \.element.id) { index, item in
                if index > 0 { CardRule() }
                HStack(spacing: 8) {
                    Button {
                        Task { await switchTo(item) }
                    } label: {
                        savedRow(item)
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
            if !otherSaved.isEmpty { CardRule() }
            Button {
                Task { await scan() }
            } label: {
                HStack(spacing: 9) {
                    if scanning {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 13, weight: .medium))
                    }
                    Text(scanning ? "扫描中…" : (surveys.isEmpty ? "扫描周边 Wi-Fi" : "重新扫描"))
                        .font(UI.row())
                    Spacer(minLength: 8)
                }
                .padding(.vertical, UI.rowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(scanning || busy)

            ForEach(surveys) { item in
                CardRule()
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

    private var optionsEntry: some View {
        NavigationLink {
            RepeaterOptionsView()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.blue)
                    .frame(width: 18, alignment: .leading)
                Text("中继设置")
                    .font(UI.cardTitle())
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(optionsSummary)
                    .font(UI.label())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .cardSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var optionsSummary: String {
        var parts: [String] = []
        parts.append(rep.autoSwitch ? "自动切换" : "不自动切")
        parts.append(rep.lockBand.isEmpty ? "频段自动" : bandLabel(rep.lockBand))
        if rep.disguise { parts.append("伪装") }
        if rep.macMode != "default" {
            parts.append(rep.macMode == "random" ? "随机 MAC" : (rep.macMode == "manual" ? "手动 MAC" : "克隆 MAC"))
        }
        return parts.joined(separator: " · ")
    }

    private func savedRow(_ item: RepeaterSavedNetwork) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.ssid.isEmpty ? "—" : item.ssid)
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
                .font(.system(size: 13))
                .foregroundStyle(.blue)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, UI.rowPadding)
        .contentShape(Rectangle())
    }

    private func surveyRow(_ item: RepeaterSurvey) -> some View {
        let current = isSameAccessPoint(ssid: item.ssid, bssid: item.bssid)
        return HStack(spacing: 10) {
            Image(systemName: current ? "wifi" : (item.secured ? "lock.fill" : "wifi"))
                .font(.system(size: 11))
                .foregroundStyle(current ? NetPalette.wan : Color.secondary)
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
                    .font(.system(size: 12.5))
                    .foregroundStyle(NetPalette.wan)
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

    // MARK: - 以太网面板

    private var wiredPanel: some View {
        let shownIP = !info.wanLiveIP.isEmpty ? info.wanLiveIP : (info.uplink == .wired ? info.uplinkIP : "")
        let shownGW = !info.wanLiveGateway.isEmpty ? info.wanLiveGateway : (info.uplink == .wired ? info.uplinkGateway : "")

        return CardPanel("以太网", icon: "cable.connector", trailing: wiredStateLabel) {
            HStack(alignment: .top, spacing: 12) {
                MetricCell(label: "端口", value: info.wanPort?.name ?? "—")
                MetricCell(label: "协商速率", value: info.bestPortLabel)
            }
            .padding(.vertical, UI.rowPadding)

            CardRule()
            HStack(alignment: .top, spacing: 12) {
                MetricCell(label: "地址获取", value: info.wanProtoLabel, valueWeight: .semibold)
                MetricCell(label: "接口状态",
                           value: info.wanDisabled ? "已停用" : (info.wanUp ? "已启用并连通" : "已启用"))
            }
            .padding(.vertical, UI.rowPadding)

            if !shownIP.isEmpty || !shownGW.isEmpty {
                CardRule()
                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "IP 地址", value: emptyDash(shownIP))
                    MetricCell(label: "网关", value: emptyDash(shownGW))
                }
                .padding(.vertical, UI.rowPadding)
            }

            CardRule()
            NavigationLink {
                EthernetSettingsView()
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 18, alignment: .leading)
                        .foregroundStyle(.blue)
                    Text("以太网设置").font(UI.row())
                    Spacer(minLength: 8)
                    Text(info.wanProtoLabel)
                        .font(UI.label())
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, UI.rowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            CardRule()
            if info.wanDisabled {
                primaryButton("启用以太网口", icon: "power") {
                    Task { await toggleEthernet(enabled: true) }
                }
                .padding(.top, 10)
                .padding(.bottom, 6)
            } else {
                Button {
                    pendingDisableWan = true
                } label: {
                    actionRow("停用以太网口", icon: "power",
                              tint: Color(red: 0.85, green: 0.25, blue: 0.22))
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }

            Text("插上网线且启用后，以太网优先级高于中继与热点共享，会自动接管上网。")
                .font(UI.label())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private var wiredStateLabel: String {
        if info.wanDisabled { return "已停用" }
        if info.wanUp, !info.wanLiveIP.isEmpty || info.uplink == .wired { return "已连接" }
        return info.wanCable ? "已插网线，未联网" : "未插网线"
    }

    // MARK: - 热点共享 / 蜂窝面板

    private var cellularPanel: some View {
        CardPanel(rep.modemPresent ? "蜂窝网络" : "热点共享",
                  icon: rep.modemPresent ? "antenna.radiowaves.left.and.right" : "personalhotspot",
                  trailing: cellularTrailing) {
            if let usb = rep.usbUplink {
                tetheredBody(usb)
            } else {
                cellularEmpty
            }

            if rep.modemPresent { modemBody }

            if rep.usbUplink == nil, !rep.modemPresent {
                Text("数据线连上手机后，手机上打开「USB 网络共享」，这一页会自动出现这台手机。")
                    .font(UI.label())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder
    private func tetheredBody(_ usb: UsbUplink) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "personalhotspot")
                .font(.system(size: 15))
                .foregroundStyle(tetherOn ? NetPalette.wan : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(usb.label)
                    .font(UI.row())
                    .lineLimit(1)
                Text(usb.connected ? "已经分到地址" : "已插上，还没分到地址")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if info.uplink == .tethering {
                Text("使用中")
                    .font(UI.label())
                    .foregroundStyle(NetPalette.wan)
            }
        }
        .padding(.vertical, 12)

        CardRule()
        HStack(alignment: .top, spacing: 12) {
            MetricCell(label: "接口", value: usb.name)
            MetricCell(label: "地址", value: usb.ip.isEmpty ? "—" : usb.ip)
        }
        .padding(.vertical, UI.rowPadding)

        if !usb.manufacturer.isEmpty || !usb.product.isEmpty {
            CardRule()
            HStack(alignment: .top, spacing: 12) {
                MetricCell(label: "厂商", value: usb.manufacturer.isEmpty ? "—" : usb.manufacturer)
                MetricCell(label: "型号", value: usb.product.isEmpty ? "—" : usb.product)
            }
            .padding(.vertical, UI.rowPadding)
        }

        if tetherOn, info.uplink == .repeater {
            CardRule()
            Button {
                pendingSwitchToTether = true
            } label: {
                actionRow("断开中继，改用热点共享上网", icon: "arrow.right.circle", tint: .blue)
            }
            .buttonStyle(.plain)
            .disabled(busy)
        }

        CardRule()
        if tetherOn {
            Button {
                pendingTetherOff = true
            } label: {
                actionRow("断开热点共享", icon: "xmark.circle",
                          tint: Color(red: 0.85, green: 0.25, blue: 0.22))
            }
            .buttonStyle(.plain)
            .disabled(busy)
        } else {
            primaryButton("连接这条热点共享", icon: "arrow.right") {
                Task { await connectTether(usb) }
            }
            .padding(.top, 10)
            .padding(.bottom, 4)
        }
    }

    private var cellularEmpty: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "personalhotspot")
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text("没有检测到热点共享设备")
                    .font(UI.row())
                Text("插入智能手机或 USB Modem 即可启动。")
                    .font(UI.label())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    private var modemBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardRule()
            HStack(alignment: .top, spacing: 12) {
                MetricCell(label: "Modem", value: "已插入")
                MetricCell(label: "SIM 卡", value: "未读取")
            }
            .padding(.vertical, UI.rowPadding)
            Text("SIM 卡、APN、频段这些要固件支持 Modem 才读得到，这台按官方接口取不到就不编。")
                .font(UI.label())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 10)
        }
    }

    private var tetherOn: Bool {
        info.uplink == .tethering || (rep.usbUplink?.connected ?? false)
    }

    private var cellularTrailing: String {
        if rep.modemPresent { return "已插入" }
        guard let usb = rep.usbUplink else { return "未检测到" }
        return usb.connected ? "已连接" : "未连接"
    }

    // MARK: - 小工具

    private func metricRow(_ left: (String, String, Color?),
                           _ right: (String, String, Color?)? = nil) -> some View {
        HStack(alignment: .top, spacing: 12) {
            MetricCell(label: left.0, value: left.1, valueColor: left.2 ?? .primary)
            if let right {
                MetricCell(label: right.0, value: right.1, valueColor: right.2 ?? .primary)
            }
        }
        .padding(.vertical, UI.rowPadding)
    }

    private func actionRow(_ title: String, icon: String, tint: Color = .primary) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 18, alignment: .leading)
            Text(title).font(UI.row())
            Spacer(minLength: 8)
        }
        .foregroundStyle(tint)
        .padding(.vertical, UI.rowPadding)
        .contentShape(Rectangle())
    }

    private func primaryButton(_ title: String, icon: String,
                               enabled: Bool = true,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 15, weight: .medium))
                Spacer(minLength: 8)
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(enabled ? NetPalette.wan : Color(.systemGray3))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || busy)
    }

    private func emptyDash(_ text: String) -> String { text.isEmpty ? "—" : text }

    private func bandLabel(_ raw: String) -> String {
        switch raw {
        case "2g": return "2.4G"
        case "5g": return "5G"
        case "6g": return "6G"
        default: return raw
        }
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

    // MARK: - 读写动作

    private func seed() {
        guard !seeded else { return }
        seeded = true
        if let active = activeMode { mode = active }
    }

    private func scan() async {
        guard !scanning else { return }
        scanning = true
        surveys = await model.loadRepeaterSurveys()
        scanning = false
    }

    private func pick(_ item: RepeaterSurvey) async {
        if isSameAccessPoint(ssid: item.ssid, bssid: item.bssid) {
            if linkIsHealthy {
                pendingReconnectConfirm = true
            } else {
                await reconnectNow()
            }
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
            surveys = []
            model.notice = Notice(kind: .ok, title: "已连接",
                                  detail: item.bandLabel.isEmpty ? item.ssid : "\(item.ssid) · \(item.bandLabel)")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await model.forceFreshNetworkRefresh()
            return
        }
        errorText = problem
    }

    private func switchTo(_ item: RepeaterSavedNetwork, band: String? = nil) async {
        if item.ssid == rep.ssid, isSameAccessPoint(ssid: item.ssid, bssid: item.bssid) {
            if linkIsHealthy {
                pendingReconnectConfirm = true
            } else {
                await reconnectNow()
            }
            return
        }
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
            model.notice = Notice(kind: .info, title: "中继已开启", detail: "请从下方选一个上级网络")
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

    // MARK: - 热点共享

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
                                  detail: "因为中继优先级更高；点卡片里的「断开中继，改用热点共享上网」即可切走。")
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
