import SwiftUI
import UIKit

/// 局域网与端口（v3.8.0 彻底重构）。
///
/// 对齐现代卡片流设计：
/// 1. 物理网口硬件背板卡：矢量 RJ45 插口 + 实时链路指示灯 + 协商速率 / 双工汇总；
/// 2. 局域网与 DHCP 地址池融合卡：网关与点分十进制掩码 + 一键复制 + 地址池区间刻度条 + 独立编辑弹窗；
/// 3. 路由器网关 IP 保持只读防断连，修改完 DHCP 自动强刷路由器配置快照。
struct LanSettingsView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    @State private var showDhcpEditor = false
    @State private var refreshing = false
    @State private var copiedIP = false
    @State private var copyResetTask: Task<Void, Never>?

    private var info: NetworkInfo { model.network }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                portPanelCard
                lanOverviewCard
                gatewayNoteBanner
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, 12)
            .padding(.bottom, 44)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("局域网与端口")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if refreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await refreshNow() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .navBarTint()
                    .accessibilityLabel("刷新端口与局域网状态")
                }
            }
        }
        .sheet(isPresented: $showDhcpEditor) {
            LanDhcpEditSheet()
                .presentationBackground(Color.clear)
        }
        .onDisappear {
            copyResetTask?.cancel()
        }
    }

    private func refreshNow() async {
        guard !refreshing else { return }
        refreshing = true
        await model.forceFreshNetworkRefresh()
        refreshing = false
    }

    // MARK: - 物理网口硬件视觉卡

    private var portPanelCard: some View {
        let ports = info.ports
        let upCount = ports.filter(\.up).count
        let pillText = ports.isEmpty ? "读取中" : "\(upCount)/\(ports.count) 已连接"
        let hasUp = upCount > 0

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                CardTitle(title: "物理网口", icon: "cable.connector")
                Spacer(minLength: 8)
                LanStatusPill(text: pillText,
                              tone: hasUp ? .live : .neutral)
            }

            if ports.isEmpty {
                Text("正在采集物理网口链路状态…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else if ports.count <= 2 {
                HStack(spacing: 10) {
                    ForEach(ports) { port in
                        PortSlotTile(port: port, wanCable: info.wanCable)
                    }
                }
            } else {
                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ], spacing: 10) {
                    ForEach(ports) { port in
                        PortSlotTile(port: port, wanCable: info.wanCable)
                    }
                }
            }

            CardRule()

            WifiMetricRow(items: [
                WifiMetric(id: "wan", label: "WAN 状态", value: wanSummaryLabel),
                WifiMetric(id: "wired", label: "有线终端", value: "\(info.onlineWired) 台"),
                WifiMetric(id: "maxspd", label: "最高协商", value: maxPortSpeedLabel)
            ])
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private var wanSummaryLabel: String {
        if info.wanDisabled { return "已停用" }
        if info.wanUp { return "已联网" }
        return info.wanCable ? "已插网线" : "未插网线"
    }

    private var maxPortSpeedLabel: String {
        let top = info.ports.filter(\.up).map(\.speed).max() ?? 0
        guard top > 0 else { return "—" }
        if top >= 1000 {
            let gbps = Double(top) / 1000.0
            return gbps == floor(gbps)
                ? String(format: "%.0f Gbps", gbps)
                : String(format: "%.1f Gbps", gbps)
        }
        return "\(top) Mbps"
    }

    // MARK: - 局域网与 DHCP 融合卡

    private var lanOverviewCard: some View {
        let start = Int(info.dhcpStart) ?? 0
        let limit = Int(info.dhcpLimit) ?? 0
        let end = (start > 0 && limit > 0) ? min(254, start + limit - 1) : 0
        let hasPool = start > 0 && end >= start
        let poolCount = hasPool ? (end - start + 1) : 0
        let rangeText = hasPool ? ".\(start) – .\(end)" : "—"
        let leaseText = Self.leaseLabel(info.dhcpLease.isEmpty ? "12h" : info.dhcpLease)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                CardTitle(title: "局域网", icon: "network")
                Spacer(minLength: 8)
                if info.lanSubnetLabel != "—" {
                    LanStatusPill(text: info.lanSubnetLabel, tone: .accent)
                }
            }

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("路由器网关")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(info.lanIP.isEmpty ? "—" : info.lanIP)
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                    Text("子网掩码  \(info.lanMaskText)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Spacer(minLength: 8)

                if !info.lanIP.isEmpty {
                    Button {
                        copyGatewayIP()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedIP ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(copiedIP ? "已复制" : "复制")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(copiedIP ? WifiPalette.liveInk : .blue)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(
                            (copiedIP ? WifiPalette.live : Color.blue).opacity(colorScheme == .dark ? 0.16 : 0.10),
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            CardRule()

            DhcpPoolBar(start: start,
                        end: end,
                        poolCount: poolCount,
                        usedCount: info.leaseCount)

            CardRule()

            WifiMetricRow(items: [
                WifiMetric(id: "leases", label: "已用租约", value: info.leaseCount > 0 ? "\(info.leaseCount) 个" : "0 个"),
                WifiMetric(id: "range", label: "分配范围", value: rangeText),
                WifiMetric(id: "lease", label: "租约时长", value: leaseText)
            ])

            WifiCardActionButton(title: "修改 DHCP 设置",
                                 tint: .blue,
                                 ink: .blue,
                                 enabled: info.loaded && !info.lanIP.isEmpty) {
                showDhcpEditor = true
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private var gatewayNoteBanner: some View {
        WifiTipBanner(
            text: "路由器网关 IP 保持只读，避免修改后导致当前 SSH 连接立即断开；如需修改网段请前往网页后台操作。",
            tint: .blue
        )
    }

    private func copyGatewayIP() {
        UIPasteboard.general.string = info.lanIP
        copiedIP = true
        model.notice = Notice(kind: .ok, title: "已复制网关地址", detail: info.lanIP)
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            copiedIP = false
        }
    }

    static func leaseLabel(_ value: String) -> String {
        switch value {
        case "1h": return "1 小时"
        case "12h": return "12 小时"
        case "1d": return "1 天"
        case "7d": return "7 天"
        case "infinite": return "永久"
        default: return value
        }
    }
}

// MARK: - 网口硬件卡槽与矢量 RJ45 图形

private struct PortSlotTile: View {
    let port: NetPortInfo
    let wanCable: Bool

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(BackgroundImageStore.onKey) private var bgOn = false
    @AppStorage(BackgroundImageStore.opacityKey) private var bgOpacity = 0.6

    private var isWAN: Bool { port.role == "WAN" }
    private var dark: Bool { colorScheme == .dark }
    private var accent: Color { isWAN ? .blue : WifiPalette.iot }

    private var statusText: String {
        if port.up {
            if port.speed >= 1000 {
                let g = Double(port.speed) / 1000.0
                return g == floor(g) ? String(format: "%.0f Gbps", g) : String(format: "%.1f Gbps", g)
            }
            return port.speed > 0 ? "\(port.speed) Mbps" : "已连接"
        }
        if isWAN {
            return wanCable ? "未联网" : "未插网线"
        }
        return "未连接"
    }

    private var duplexText: String {
        guard port.up else { return "待接入" }
        switch port.duplex {
        case "full": return "全双工"
        case "half": return "半双工"
        default: return "链路正常"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        let alpha = SurfaceAlpha.fill(on: bgOn, value: bgOpacity)

        return VStack(spacing: 10) {
            HStack(spacing: 6) {
                Text(port.role)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(port.up ? accent : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (port.up ? accent : Color.secondary).opacity(dark ? 0.18 : 0.11),
                        in: Capsule()
                    )

                Spacer(minLength: 4)

                HStack(spacing: 3.5) {
                    Circle()
                        .fill(port.up ? WifiPalette.live : Color(.systemGray4))
                        .frame(width: 6, height: 6)
                        .shadow(color: port.up ? WifiPalette.live.opacity(0.6) : .clear, radius: 3)
                    Circle()
                        .fill(port.up && port.speed >= 1000 ? accent : Color(.systemGray4).opacity(0.6))
                        .frame(width: 5, height: 5)
                }
            }

            RJ45PortGlyph(connected: port.up, accent: accent)
                .frame(width: 54, height: 42)
                .padding(.vertical, 2)

            VStack(spacing: 2) {
                Text(port.name.isEmpty ? "—" : port.name)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(statusText)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(port.up ? Color.primary : Color.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(duplexText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background {
            shape.fill(port.up
                       ? accent.opacity((dark ? 0.08 : 0.045) * alpha)
                       : Color.primary.opacity((dark ? 0.05 : 0.03) * alpha))
        }
        .overlay {
            shape.strokeBorder(
                port.up ? accent.opacity(dark ? 0.30 : 0.20) : Color(.separator).opacity(0.45),
                lineWidth: 0.75
            )
        }
    }
}

/// 纯 SwiftUI 绘制的 RJ45 硬件插口矢量图标。
private struct RJ45PortGlyph: View {
    let connected: Bool
    let accent: Color

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let shellFill = dark ? Color.white.opacity(0.06) : Color.black.opacity(0.035)
        let cavityFill = dark ? Color.black.opacity(0.42) : Color.black.opacity(0.07)
        let pinColor: Color = connected ? Color(red: 0.92, green: 0.72, blue: 0.25) : Color.secondary.opacity(0.35)

        return ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(shellFill)
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(
                            connected ? accent.opacity(0.45) : Color.secondary.opacity(0.22),
                            lineWidth: 1
                        )
                }

            VStack(spacing: 0) {
                // 顶部水晶头卡扣凹槽
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(cavityFill)
                    .frame(width: 14, height: 4)

                // 中央矩形内腔
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(cavityFill)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(connected ? accent.opacity(0.35) : Color.clear, lineWidth: 0.6)
                        }

                    // 8 根精细金属弹片
                    HStack(spacing: 2.3) {
                        ForEach(0..<8, id: \.self) { _ in
                            Capsule()
                                .fill(pinColor)
                                .frame(width: 1.4, height: 8)
                        }
                    }
                    .padding(.bottom, 3)
                }
                .frame(width: 34, height: 22)
            }
        }
    }
}

// MARK: - DHCP 地址池区间刻度条

private struct DhcpPoolBar: View {
    let start: Int
    let end: Int
    let poolCount: Int
    let usedCount: Int

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let hasPool = start > 0 && end >= start && poolCount > 0
        let leftFrac = hasPool ? CGFloat(min(max(start, 1), 254)) / 254.0 : 0
        let rightFrac = hasPool ? CGFloat(min(max(end, 1), 254)) / 254.0 : 0
        let spanFrac = max(0.06, rightFrac - leftFrac)
        let fillRatio = hasPool ? CGFloat(min(max(usedCount, 0), poolCount)) / CGFloat(poolCount) : 0

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("DHCP 地址池")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text(hasPool ? "已用 \(usedCount) / 共 \(poolCount) 个" : "未获取到池配置")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            GeometryReader { geo in
                let w = geo.size.width
                let barX = w * leftFrac
                let barW = max(14, w * spanFrac)
                let usedW = barW * fillRatio

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(dark ? 0.12 : 0.08))

                    if hasPool {
                        Capsule()
                            .fill(Color.blue.opacity(dark ? 0.30 : 0.22))
                            .frame(width: barW)
                            .offset(x: barX)

                        if usedW > 0 {
                            Capsule()
                                .fill(Color.blue)
                                .frame(width: max(5, usedW))
                                .offset(x: barX)
                        }
                    }
                }
            }
            .frame(height: 8)

            HStack {
                Text(".1 网关")
                Spacer()
                if hasPool {
                    Text(".\(start) – .\(end)")
                        .foregroundStyle(.blue)
                        .fontWeight(.medium)
                }
                Spacer()
                Text(".254")
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
    }
}

private struct LanStatusPill: View {
    enum Tone { case neutral, accent, live }
    let text: String
    var tone: Tone = .neutral

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let color: Color = {
            switch tone {
            case .neutral: return .secondary
            case .accent: return .blue
            case .live: return WifiPalette.liveInk
            }
        }()
        let bg: Color = {
            switch tone {
            case .neutral: return Color.primary.opacity(dark ? 0.10 : 0.06)
            case .accent: return Color.blue.opacity(dark ? 0.18 : 0.10)
            case .live: return WifiPalette.live.opacity(dark ? 0.18 : 0.12)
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
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(bg, in: Capsule())
    }
}

// MARK: - DHCP 设置弹窗

private struct LanDhcpEditSheet: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var startText = ""
    @State private var endText = ""
    @State private var lease = "12h"
    @State private var busy = false
    @State private var errorText: String?
    @State private var seeded = false

    private static let leaseOptions = ["1h", "12h", "1d", "7d", "infinite"]

    private var info: NetworkInfo { model.network }

    private var prefix: String {
        let parts = info.lanIP.split(separator: ".")
        guard parts.count == 4 else { return "" }
        return parts.dropLast().joined(separator: ".")
    }

    private var leaseChoices: [String] {
        Self.leaseOptions.contains(lease) ? Self.leaseOptions : [lease] + Self.leaseOptions
    }

    private var dirty: Bool {
        guard seeded,
              let start = Int(info.dhcpStart),
              let limit = Int(info.dhcpLimit), limit > 0 else { return false }
        let originalLease = info.dhcpLease.isEmpty ? "12h" : info.dhcpLease
        return startText != String(start)
            || endText != String(start + limit - 1)
            || lease != originalLease
    }

    private var previewPoolText: String {
        guard let start = Int(startText), let end = Int(endText) else { return "请输入有效的起始和结束地址" }
        guard start < end else { return "起始地址必须小于结束地址" }
        let count = end - start + 1
        let range = prefix.isEmpty ? ".\(start) – .\(end)" : "\(prefix).\(start) – \(prefix).\(end)"
        return "\(range) · 共 \(count) 个可用地址"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: UI.cardSpacing) {
                    rangeCard
                    leaseCard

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
                .padding(.top, 14)
                .padding(.bottom, 32)
            }
            .scrollBounceBehavior(.basedOnSize)
            .themedScrollBackground()
            .primaryButtons()
            .navigationTitle("修改 DHCP 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .navBarTint()
                        .disabled(busy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("保存") { Task { await save() } }
                            .fontWeight(.semibold)
                            .navBarTint()
                            .disabled(!dirty)
                    }
                }
            }
            .onAppear(perform: loadDefaults)
        }
    }

    private var rangeCard: some View {
        CardPanel("地址分配区间", icon: "slider.horizontal.3") {
            octetRow("起始地址", text: $startText)
            CardRule()
            octetRow("结束地址", text: $endText)
            CardRule()
            HStack {
                Text("池范围预览")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(previewPoolText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.blue)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.top, 10)
        }
    }

    private func octetRow(_ label: String, text: Binding<String>) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(UI.row())
            Spacer(minLength: 8)
            if !prefix.isEmpty {
                Text(prefix + ".")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            TextField("2–254", text: text)
                .font(.system(size: 15, weight: .semibold))
                .multilineTextAlignment(.trailing)
                .keyboardType(.numberPad)
                .monospacedDigit()
                .frame(width: 58)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.05),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .disabled(busy)
        }
        .padding(.vertical, 8)
    }

    private var leaseCard: some View {
        let dark = colorScheme == .dark
        return CardPanel("租约时长", icon: "clock") {
            LazyVGrid(columns: [
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8)
            ], spacing: 8) {
                ForEach(leaseChoices, id: \.self) { value in
                    let selected = lease == value
                    Button {
                        lease = value
                    } label: {
                        Text(LanSettingsView.leaseLabel(value))
                            .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.blue : Color.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                selected
                                ? Color.blue.opacity(dark ? 0.22 : 0.12)
                                : Color.primary.opacity(dark ? 0.08 : 0.045),
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(selected ? Color.blue.opacity(0.45) : Color.clear, lineWidth: 0.8)
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
            .padding(.top, 4)
        }
    }

    private func loadDefaults() {
        guard !seeded,
              let start = Int(info.dhcpStart),
              let limit = Int(info.dhcpLimit), limit > 0 else { return }
        startText = String(start)
        endText = String(start + limit - 1)
        lease = info.dhcpLease.isEmpty ? "12h" : info.dhcpLease
        seeded = true
    }

    private func save() async {
        guard !busy else { return }

        guard let start = Int(startText), let end = Int(endText),
              (2...254).contains(start), (2...254).contains(end) else {
            errorText = "地址末段只能填写 2–254 之间的整数"
            return
        }
        guard start < end else {
            errorText = "起始地址必须小于结束地址"
            return
        }
        if let routerOctet = info.lanIP.split(separator: ".").last.flatMap({ Int($0) }),
           (start...end).contains(routerOctet) {
            errorText = "地址池范围不能包含路由器自身的 IP 末段（.\(routerOctet)）"
            return
        }

        busy = true
        errorText = nil
        let problem = await model.saveLanDHCP(start: start, end: end, lease: lease)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok,
                                  title: "DHCP 已保存",
                                  detail: "\(prefix).\(start) – \(prefix).\(end)")
            await model.forceFreshNetworkRefresh()
            dismiss()
            return
        }
        errorText = problem
    }
}
