import SwiftUI
import UIKit

/// 无线页的四类网络分屏（v3.7.1 彻底重构版）。
///
/// - 上半部分（L26–500）保留公共小件，供 `ScheduleView.swift` 与弹窗共同复用；
/// - 下半部分彻底重构主网络与附加网络（访客 / IoT / MLO）视觉与结构：
///   - 主网络页：`heroSpectrumCard`（在线数大号标题 + 无边框平滑高斯频谱波峰）+ 每频段一张融合控制卡；
///   - 附加网络页：`GuestIsolationHero` / `IotCoverageHero` / `MloAggregateHero` 现代矢量英雄视觉 + 融合控制卡；
///   - 全程去除了套盒嵌套与杂乱带框小标签，严守「一页一族主色」与深浅色 / 自定义背景透明度自适应。

// MARK: - 配色补充

extension WifiPalette {
    /// IoT 清透冰青（#06A5C9 / #38BDF8）。
    static var iot: Color { wifiTone((0.02, 0.65, 0.79), (0.22, 0.74, 0.97)) }
    /// IoT 文字青（#027A96 / #7DD3FC）。
    static var iotInk: Color { wifiTone((0.01, 0.48, 0.59), (0.49, 0.83, 0.99)) }
    /// 广播绿点（明快苹果绿 #28CD41 / #30D158）。
    static var live: Color { wifiTone((0.16, 0.80, 0.25), (0.19, 0.82, 0.35)) }
    /// 广播文字绿（#178E2E / #6EE787）。
    static var liveInk: Color { wifiTone((0.09, 0.56, 0.18), (0.43, 0.91, 0.53)) }
}

// MARK: - 小工具

/// `2.4` → `2.4G`，`S1G` → `Sub-1G`。三个页面共用。
func wifiShortBand(_ raw: String) -> String {
    switch raw {
    case "": return "无线"
    case "2.4": return "2.4G"
    case "S1G": return "Sub-1G"
    default: return raw + "G"
    }
}

/// 制式那一行（`802.11be`）：`htmode` 的前缀就是制式，后面的数字是频宽。
func wifiStandard(_ band: WifiBandInfo) -> String {
    let mode = band.htmode.uppercased()
    if mode.hasPrefix("EHT") { return "802.11be" }
    if mode.hasPrefix("HE") { return "802.11ax" }
    if mode.hasPrefix("VHT") { return "802.11ac" }
    if mode.hasPrefix("HT") { return "802.11n" }
    return "—"
}

/// 「自动 · CH 6 · 40 MHz」/「CH 149 · 160 MHz」。
func wifiChannelLine(_ band: WifiBandInfo) -> String {
    var parts: [String] = []
    if band.channelMode == "auto" || band.channelMode.isEmpty {
        parts.append(band.channel > 0 ? "自动 · CH \(band.channel)" : "自动信道")
    } else {
        parts.append("CH \(band.channelMode)")
    }
    if !band.width.isEmpty { parts.append(band.width + " MHz") }
    return parts.joined(separator: " · ")
}

/// 密码只显示圆点，长度也统一 8 个——太长的圆点会挤掉右边的「复制」。
func wifiMaskedKey(_ key: String) -> String {
    key.isEmpty ? "未设置" : "••••••••"
}

// MARK: - 卡片容器

/// 卡片：`CardPanel` 的兄弟版。
struct WifiCard<Content: View>: View {
    let title: String
    let icon: String
    var tint: Color = WifiPalette.accent
    var pill: WifiPill? = nil
    var trailing: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 18, alignment: .leading)

                Text(title)
                    .font(UI.cardTitle())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 8)

                if let pill {
                    pill
                } else if let trailing {
                    Text(trailing)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.bottom, 10)

            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }
}

/// 图表容器的通透表面（保留供 `ScheduleView.swift` 等外部模块复用）。
struct WifiVizSurface: ViewModifier {
    var tint: Color = WifiPalette.accent
    var radius: CGFloat = 13

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(BackgroundImageStore.onKey) private var onFlag = false
    @AppStorage(BackgroundImageStore.opacityKey) private var opacityFlag = 0.6

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let alpha = SurfaceAlpha.fill(on: onFlag, value: opacityFlag)
        let dark = colorScheme == .dark
        return content
            .background {
                shape.fill(tint.opacity((dark ? 0.055 : 0.028) * alpha))
            }
            .overlay {
                AdaptiveBorder(shape: shape,
                               color: tint,
                               width: 0.6,
                               strength: dark ? 0.20 : 0.14)
            }
    }
}

/// 卡片右上角状态胶囊。
struct WifiPill: View {
    enum Tone {
        case neutral
        case accent
        case iot
        case live
    }

    let text: String
    var tone: Tone = .neutral

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = Capsule()
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background { shape.fill(background) }
            .overlay {
                if tone == .neutral {
                    shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.11),
                                       lineWidth: 0.6)
                }
            }
    }

    private var foreground: Color {
        switch tone {
        case .neutral: return .secondary
        case .accent: return WifiPalette.ink
        case .iot: return WifiPalette.iotInk
        case .live: return WifiPalette.liveInk
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return .clear
        case .accent: return WifiPalette.accent.opacity(0.12)
        case .iot: return WifiPalette.iot.opacity(0.14)
        case .live: return WifiPalette.live.opacity(0.14)
        }
    }
}

// MARK: - 读数与标签

/// 一格读数：标签 10.5、值 13.5 半粗、副行 10。
struct WifiMetric: Identifiable {
    let label: String
    let value: String
    var sub: String? = nil

    var id: String { label }
}

/// 图下面那排三格读数（无底色、无边框）。
struct WifiMetrics: View {
    let items: [WifiMetric]

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.label)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)

                    Text(item.value)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)

                    if let sub = item.sub, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// 小胶囊标签（保留供 `ScheduleView.swift` 复用）。
struct WifiChip: View {
    let text: String
    var tint: Color? = nil
    var ink: Color? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background { shape.fill(fill) }
            .overlay { shape.strokeBorder(border, lineWidth: 0.6) }
    }

    private var foreground: Color {
        guard let tint else { return .secondary }
        return ink ?? tint
    }

    private var fill: Color {
        guard let tint else { return .clear }
        return tint.opacity(colorScheme == .dark ? 0.14 : 0.08)
    }

    private var border: Color {
        let dark = colorScheme == .dark
        guard let tint else { return Color.primary.opacity(dark ? 0.16 : 0.11) }
        return tint.opacity(dark ? 0.28 : 0.18)
    }
}

/// 频段标签（保留供 `ScheduleView.swift` 复用）。
struct WifiBandTag: View {
    let text: String
    let on: Bool
    var tint: Color = WifiPalette.accent
    var ink: Color = WifiPalette.ink

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let dark = colorScheme == .dark
        Text(text.isEmpty ? "?" : text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(on ? ink : Color.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: 44, height: 30)
            .background {
                shape.fill(on ? tint.opacity(dark ? 0.14 : 0.08) : Color.clear)
            }
            .overlay {
                shape.strokeBorder(on ? tint.opacity(dark ? 0.28 : 0.18)
                                      : Color.primary.opacity(dark ? 0.16 : 0.11),
                                   lineWidth: 0.6)
            }
    }
}

// MARK: - 通用小件

/// 提示条：8% 主色淡底 + 16% 细边 + 圆角 11。
struct WifiTipBanner: View {
    let text: String
    var tint: Color = WifiPalette.accent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(tint)
                .padding(.top, 1)

            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background { shape.fill(tint.opacity(0.08)) }
        .overlay { shape.strokeBorder(tint.opacity(0.16), lineWidth: 0.6) }
    }
}

/// 一行「名 — 值」。
struct WifiKvRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 14))
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(value)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.vertical, 9)
    }
}

/// 实底主按钮：高 42、圆角 12、14 半粗白字。
struct WifiPrimaryButton: View {
    let text: String
    var tint: Color = WifiPalette.accent
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(enabled ? Color.white : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(enabled ? tint : Color.primary.opacity(0.08))
                }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// 淡底软按钮：高 38、圆角 11。
struct WifiSoftButton: View {
    let text: String
    var tint: Color = WifiPalette.accent
    var ink: Color = WifiPalette.ink
    var enabled: Bool = true
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let dark = colorScheme == .dark
        Button(action: action) {
            Text(text)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(enabled ? ink : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background {
                    shape.fill(enabled ? tint.opacity(dark ? 0.15 : 0.09) : Color.primary.opacity(0.05))
                }
                .overlay {
                    if enabled {
                        shape.strokeBorder(tint.opacity(dark ? 0.24 : 0.16), lineWidth: 0.6)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// 密码行（保留签名以维持外部兼容性）。
struct WifiKeyRow: View {
    let key: String
    let revealed: Bool
    var indent: CGFloat = 0
    var tint: Color = WifiPalette.ink
    let onReveal: () -> Void
    let onCopy: () -> Void
    var onShare: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 7) {
            Text("密码 \(revealed ? key : wifiMaskedKey(key))")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            Button(action: onReveal) {
                Image(systemName: revealed ? "eye.slash" : "eye")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                onCopy()
                copied = true
                copyResetTask?.cancel()
                copyResetTask = Task {
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    guard !Task.isCancelled else { return }
                    copied = false
                }
            } label: {
                Text(copied ? "已复制" : "复制")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onShare {
                Button(action: onShare) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.13),
                                              lineWidth: 0.6)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, indent)
        .padding(.top, 2)
        .padding(.bottom, 5)
    }
}

// MARK: - 主网络页（v3.7.1 全新视觉与单卡融合设计）

/// 主网络页：全景无线频谱卡 + 单频段融合控制卡（SSID/开关 + 射频参数微底条 + 密码动作）。
struct WifiMainPage: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    @Binding var busyBands: Set<String>
    @Binding var externalError: String?
    let onConfirmClose: (WifiBandInfo) -> Void

    @State private var editingBand: WifiBandInfo?
    @State private var editingRadio: WifiBandInfo?
    @State private var qrTarget: WifiQrPayload?
    @State private var revealed: Set<String> = []
    @State private var copiedIDs: Set<String> = []
    @State private var errorText: String?

    private var info: NetworkInfo { model.network }
    private var amber: Color { WifiPalette.amber }
    private var dark: Bool { colorScheme == .dark }

    private var bands: [WifiBandInfo] {
        info.bands.sorted { bandRank($0.band) < bandRank($1.band) }
    }

    private func bandRank(_ band: String) -> Int {
        switch band {
        case "6": return 0
        case "5": return 1
        case "2.4": return 2
        default: return 3
        }
    }

    private var mainGroup: WifiNetGroup? { info.wifiGroups.first { $0.kind == .main } }
    private var liveBands: [WifiBandInfo] { bands.filter(\.up) }
    private var clientCount: Int { bands.reduce(0) { $0 + $1.clients } }

    private var powerBand: WifiBandInfo? {
        let live = bands.filter { $0.ssidOn && !$0.radioOff }
        if let busy = live.max(by: { $0.clients < $1.clients }) { return busy }
        return bands.first
    }

    private var maxWidthText: String {
        let pool = liveBands.isEmpty ? bands : liveBands
        let best = pool.compactMap { Int($0.width) }.max() ?? 0
        return best > 0 ? "\(best) MHz" : "—"
    }

    private func isRepeaterLocked(_ band: WifiBandInfo) -> Bool {
        info.isRepeaterLocked(band: band.band)
    }

    private var offBandNames: [String] {
        bands.filter { !($0.ssidOn && !$0.radioOff) }.map { wifiShortBand($0.band) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                heroSpectrumCard

                ForEach(bands) { band in
                    bandCard(band)
                }

                if let errorText {
                    WifiErrorNote(text: errorText) { self.errorText = nil }
                }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .sheet(item: $editingBand) { band in
            WifiBandSheet(band: band, isLastLive: liveBands.count <= 1)
                .presentationBackground(Color.clear)
        }
        .sheet(item: $editingRadio) { band in
            WifiRadioEditorSheet(band: band)
                .presentationBackground(Color.clear)
        }
        .sheet(item: $qrTarget) { payload in
            WifiQrSheet(payload: payload)
                .presentationBackground(Color.clear)
        }
        .onChange(of: externalError) { _, next in
            if let next { errorText = next }
        }
    }

    // MARK: 全景无线频谱卡

    private var heroSpectrumCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("无线总览")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(clientCount)")
                            .font(.system(size: 28, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                        Text("台在线")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    Circle()
                        .fill(liveBands.isEmpty ? Color.secondary.opacity(0.45) : WifiPalette.live)
                        .frame(width: 5.5, height: 5.5)
                    Text("\(liveBands.count)/\(bands.count) 广播中")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(liveBands.isEmpty ? Color.secondary : WifiPalette.liveInk)
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    liveBands.isEmpty
                        ? Color.primary.opacity(0.06)
                        : WifiPalette.live.opacity(dark ? 0.16 : 0.12),
                    in: Capsule()
                )
            }

            VStack(spacing: 12) {
                ForEach(bands) { band in
                    spectrumTrackRow(band)
                }
            }
            .padding(.top, 2)

            CardRule()

            WifiMetrics(items: [
                WifiMetric(label: "活跃频段",
                           value: liveBands.isEmpty
                               ? "已关闭"
                               : liveBands.map { wifiShortBand($0.band) }.joined(separator: " + "),
                           sub: offBandNames.isEmpty ? "全频段已开启" : "\(offBandNames.joined(separator: "/")) 已关"),
                WifiMetric(label: "峰值频宽",
                           value: maxWidthText,
                           sub: powerBand.map { wifiStandard($0) } ?? "—"),
                WifiMetric(label: "发射功率",
                           value: powerBand?.powerLabel ?? "最大",
                           sub: powerBand.map { "\(wifiShortBand($0.band)) 参考" } ?? "—")
            ])
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func spectrumTrackRow(_ band: WifiBandInfo) -> some View {
        let on = band.ssidOn && !band.radioOff
        return VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(envelopeLabel(band))
                    .font(.system(size: 11.5, weight: on ? .semibold : .medium))
                    .foregroundStyle(on ? Color.primary : Color.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Spacer(minLength: 6)

                Text(envelopeStatus(band, on: on))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isRepeaterLocked(band) && on ? amber : Color.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            WifiSpectrumWaveTrack(center: envelopeCenter(band),
                                  half: envelopeHalf(band),
                                  tint: WifiPalette.accent,
                                  live: on)
                .frame(height: 36)
        }
    }

    private func envelopeStatus(_ band: WifiBandInfo, on: Bool) -> String {
        if on, isRepeaterLocked(band) { return "中继锁定 · \(band.clients) 台" }
        return on ? "\(band.clients) 台" : "已关闭"
    }

    private func envelopeLabel(_ band: WifiBandInfo) -> String {
        var parts: [String] = [wifiShortBand(band.band)]
        let pinned = band.channelMode.isEmpty || band.channelMode == "auto"
        if pinned {
            parts.append(band.channel > 0 ? "自动 · CH \(band.channel)" : "自动")
        } else {
            parts.append("CH \(band.channelMode)")
        }
        if !band.width.isEmpty { parts.append(band.width + "MHz") }
        return parts.joined(separator: " · ")
    }

    private func envelopeHalf(_ band: WifiBandInfo) -> CGFloat {
        switch band.width {
        case "160": return 0.22
        case "80": return 0.16
        case "40": return 0.11
        case "20": return 0.08
        default: return 0.10
        }
    }

    private func envelopeCenter(_ band: WifiBandInfo) -> CGFloat {
        let options = band.channelOptions
        guard !options.isEmpty, band.channel > 0,
              let index = options.firstIndex(of: band.channel) else { return 0.5 }
        return (CGFloat(index) + 0.5) / CGFloat(options.count)
    }

    // MARK: 单频段融合控制卡

    private func bandCard(_ band: WifiBandInfo) -> some View {
        let on = band.ssidOn && !band.radioOff
        let locked = isRepeaterLocked(band)
        let key = keyFor(band)

        return VStack(alignment: .leading, spacing: 12) {
            // 1. 头部：频段徽章 + SSID/精简状态 + 开关（纯展示，统一由底部「修改设置」入口编辑）
            HStack(spacing: 12) {
                bandBadge(band, on: on)

                VStack(alignment: .leading, spacing: 3) {
                    Text(band.ssid.isEmpty ? "未命名" : band.ssid)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 0) {
                        Text(bandMetaLine(band, on: on))
                            .foregroundStyle(.secondary)
                        if locked {
                            Text(" · 中继锁定")
                                .foregroundStyle(amber)
                        }
                    }
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                bandSwitch(band)
            }

            // 2. 射频参数条（无边框微填充，唯一入口进入无线配置）
            Button {
                editingRadio = band
            } label: {
                HStack(spacing: 0) {
                    radioSpecCell(label: "信道",
                                  value: band.channelSettingLabel,
                                  locked: locked)
                    radioSpecCell(label: "频宽",
                                  value: band.width.isEmpty ? "—" : "\(band.width) MHz",
                                  locked: locked)
                    radioSpecCell(label: "发射功率",
                                  value: band.powerLabel,
                                  locked: false)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(dark ? Color.white.opacity(0.05) : Color.primary.opacity(0.035))
                }
                .cardTapShape(radius: 13)
            }
            .buttonStyle(.plain)
            .disabled(!band.editable)

            // 3. 密码工具行（仅在开启且有密码时出现，只留纯粹的显隐 / 复制 / 二维码 3 颗圆钮）
            if let key, !key.isEmpty {
                CardRule()

                let shown = revealed.contains(band.id)
                let copied = copiedIDs.contains(band.id)
                HStack(spacing: 8) {
                    Button {
                        toggleReveal(band.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                            Text(shown ? key : wifiMaskedKey(key))
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(shown ? Color.primary : Color.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 6) {
                        circleActionButton(icon: shown ? "eye.slash" : "eye",
                                           label: shown ? "隐藏密码" : "显示密码") {
                            toggleReveal(band.id)
                        }
                        circleActionButton(icon: copied ? "checkmark" : "doc.on.doc",
                                           tint: copied ? WifiPalette.liveInk : .secondary,
                                           label: "复制密码") {
                            copyWithFeedback(key, id: band.id, label: band.ssid)
                        }
                        circleActionButton(icon: "qrcode", label: "Wi-Fi 二维码") {
                            qrTarget = WifiQrPayload(ssid: band.ssid,
                                                     key: key,
                                                     security: band.securityLabel,
                                                     hidden: band.hidden,
                                                     bandLabel: band.bandName)
                        }
                    }
                }
            }

            // 4. 统一底部动作按钮（全无线页统一样式、唯一网络编辑入口）
            WifiCardActionButton(title: "修改设置",
                                 tint: WifiPalette.accent,
                                 ink: WifiPalette.ink,
                                 enabled: band.editable) {
                editingBand = band
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func bandBadge(_ band: WifiBandInfo, on: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return ZStack {
            shape.fill(on
                       ? WifiPalette.accent.opacity(dark ? 0.18 : 0.10)
                       : Color.primary.opacity(dark ? 0.06 : 0.045))
            shape.strokeBorder(on
                               ? WifiPalette.accent.opacity(dark ? 0.30 : 0.22)
                               : Color.primary.opacity(dark ? 0.12 : 0.08),
                               lineWidth: 0.7)
            Text(wifiShortBand(band.band))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(on ? WifiPalette.ink : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(width: 42, height: 42)
    }

    private func bandMetaLine(_ band: WifiBandInfo, on: Bool) -> String {
        if on {
            let stateText = band.hidden ? "已隐藏" : "广播中"
            return "\(band.clients) 台在线 · \(band.securityLabel) · \(stateText)"
        }
        return "\(band.radioOff ? "射频已关" : "已关闭") · \(band.securityLabel)"
    }

    private func radioSpecCell(label: String, value: String, locked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            HStack(spacing: 3) {
                Text(value)
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(locked ? amber : Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(amber)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func circleActionButton(icon: String,
                                    tint: Color = .secondary,
                                    label: String,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(dark ? 0.09 : 0.05), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func keyFor(_ band: WifiBandInfo) -> String? {
        guard band.ssidOn, !band.radioOff else { return nil }
        guard WifiSecurity.match(band.encryption)?.needsKey ?? true else { return nil }
        if !band.key.isEmpty { return band.key }
        if let group = mainGroup, group.needsKey, !group.key.isEmpty { return group.key }
        return nil
    }

    private func bandSwitch(_ band: WifiBandInfo) -> some View {
        Group {
            if busyBands.contains(band.id) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 51, height: 31)
            } else {
                Toggle("", isOn: Binding(get: { band.ssidOn && !band.radioOff },
                                         set: { value in setBand(band, on: value) }))
                .labelsHidden()
                .blueSwitch()
                .disabled(!band.editable)
            }
        }
        .frame(width: 51)
    }

    // MARK: 写操作与交互状态

    private func toggleReveal(_ id: String) {
        if revealed.contains(id) { revealed.remove(id) } else { revealed.insert(id) }
    }

    private func copyWithFeedback(_ key: String, id: String, label: String) {
        UIPasteboard.general.string = key
        model.notice = Notice(kind: .ok, title: "密码已复制", detail: label)
        copiedIDs.insert(id)
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedIDs.remove(id)
        }
    }

    private func setBand(_ band: WifiBandInfo, on: Bool) {
        guard !busyBands.contains(band.id) else { return }
        if !on, liveBands.count <= 1 {
            onConfirmClose(band)
            return
        }
        commitBand(band, on: on)
    }

    private func commitBand(_ band: WifiBandInfo, on: Bool) {
        guard !busyBands.contains(band.id) else { return }
        busyBands.insert(band.id)
        errorText = nil
        Task {
            let problem = await model.setBandEnabled(band, on)
            busyBands.remove(band.id)
            if let problem {
                errorText = problem
                model.notice = Notice(kind: .fail, title: "没切换成功", detail: problem)
            } else {
                await model.manualRefresh()
            }
        }
    }
}

// MARK: - 平滑高斯频谱波峰

/// 无边框平滑高斯钟形频谱曲线：宽窄真实反映频宽，水平位置映射当前信道。
struct WifiSpectrumWaveTrack: View {
    let center: CGFloat
    let half: CGFloat
    let tint: Color
    let live: Bool

    var body: some View {
        Canvas { ctx, size in
            let width = size.width
            let height = size.height
            let bottom = height - 2
            let peakTop: CGFloat = 5

            // 极淡参考基线
            var basePath = Path()
            basePath.move(to: CGPoint(x: 0, y: bottom))
            basePath.addLine(to: CGPoint(x: width, y: bottom))
            ctx.stroke(basePath,
                       with: .color(Color.primary.opacity(live ? 0.10 : 0.06)),
                       style: StrokeStyle(lineWidth: 0.8))

            let safeHalf = min(max(half, 0.05), 0.34)
            let cxRatio = min(max(center, safeHalf * 0.85), 1 - safeHalf * 0.85)
            let sigma = safeHalf * 0.56

            if live {
                let steps = 64
                var wavePath = Path()
                var fillPath = Path()
                fillPath.move(to: CGPoint(x: 0, y: bottom))

                for step in 0...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let dist = (t - cxRatio) / sigma
                    let amp = exp(-dist * dist * 1.8)
                    let x = t * width
                    let y = bottom - (bottom - peakTop) * amp
                    if step == 0 {
                        wavePath.move(to: CGPoint(x: x, y: y))
                    } else {
                        wavePath.addLine(to: CGPoint(x: x, y: y))
                    }
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                }
                fillPath.addLine(to: CGPoint(x: width, y: bottom))
                fillPath.closeSubpath()

                ctx.fill(
                    fillPath,
                    with: .linearGradient(
                        Gradient(colors: [tint.opacity(0.30), tint.opacity(0.01)]),
                        startPoint: CGPoint(x: 0, y: peakTop),
                        endPoint: CGPoint(x: 0, y: bottom)
                    )
                )
                ctx.stroke(
                    wavePath,
                    with: .color(tint),
                    style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                )

                // 波峰顶点微光指示圆点
                let cx = cxRatio * width
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - 4.5, y: peakTop - 4.5, width: 9, height: 9)),
                    with: .color(tint.opacity(0.24))
                )
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - 2.5, y: peakTop - 2.5, width: 5, height: 5)),
                    with: .color(tint)
                )
            } else {
                // 未广播时画一条贴近基线的微弱虚线波峰，表明配置存在但未发射
                let steps = 48
                let lowHeight: CGFloat = 7
                var offPath = Path()
                for step in 0...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let dist = (t - cxRatio) / sigma
                    let amp = exp(-dist * dist * 1.8)
                    let x = t * width
                    let y = bottom - lowHeight * amp
                    if step == 0 {
                        offPath.move(to: CGPoint(x: x, y: y))
                    } else {
                        offPath.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                ctx.stroke(
                    offPath,
                    with: .color(Color.secondary.opacity(0.32)),
                    style: StrokeStyle(lineWidth: 1.1, dash: [4, 3])
                )
            }
        }
    }
}

// MARK: - 附加网络页（访客 / IoT / 多链路）

/// 一页一类附加网络：上方无边框现代矢量英雄卡 + 下方融合控制卡。
struct WifiSidePage: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    let kind: WifiNetGroup.Kind
    @Binding var busy: Bool
    @Binding var externalError: String?
    let onConfirmDelete: (WifiNetGroup) -> Void

    @State private var editingGroup: WifiNetGroup?
    @State private var creating = false
    @State private var qrTarget: WifiQrPayload?
    @State private var showIotDevices = false
    @State private var revealed = false
    @State private var copied = false
    @State private var errorText: String?

    private var dark: Bool { colorScheme == .dark }
    private var info: NetworkInfo { model.network }
    private var group: WifiNetGroup? { info.wifiGroups.first { $0.kind == kind } }
    private var hasNet: Bool { group?.isCreated == true }
    private var isOn: Bool { group?.isOn ?? false }

    private var tint: Color { kind == .iot ? WifiPalette.iot : WifiPalette.accent }
    private var ink: Color { kind == .iot ? WifiPalette.iotInk : WifiPalette.ink }
    private var danger: Color { WifiPalette.danger }

    private var pillTone: WifiPill.Tone {
        if !hasNet { return .neutral }
        if kind == .iot { return isOn ? .iot : .neutral }
        return isOn ? .live : .neutral
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                vizCard
                networkCard
                if let errorText { WifiErrorNote(text: errorText) { self.errorText = nil } }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .sheet(item: $editingGroup) { group in
            WifiGroupEditorSheet(group: group)
                .presentationBackground(Color.clear)
        }
        .sheet(isPresented: $creating) {
            WifiGroupCreateSheet(kind: kind, available: createBands)
                .presentationBackground(Color.clear)
        }
        .sheet(item: $qrTarget) { payload in
            WifiQrSheet(payload: payload)
                .presentationBackground(Color.clear)
        }
        .sheet(isPresented: $showIotDevices) {
            IotDevicesSheet(devices: iotClients,
                            totalCount: iotOnlineCount,
                            bandTag: iotBandTag)
                .presentationBackground(Color.clear)
        }
        .onChange(of: externalError) { _, next in
            if let next { errorText = next }
        }
    }

    // MARK: 现代矢量英雄卡

    private var vizCard: some View {
        WifiCard(title: vizTitle, icon: vizIcon, tint: tint,
                 pill: WifiPill(text: vizPillText, tone: pillTone)) {
            VStack(spacing: 12) {
                heroViz
                    .padding(.vertical, 4)

                CardRule()

                WifiMetrics(items: metrics)
            }
        }
    }

    private var vizTitle: String {
        switch kind {
        case .guest: return "访客网络隔离"
        case .iot: return "IoT 专属覆盖"
        default: return "Wi-Fi 7 多链路聚合"
        }
    }

    private var vizIcon: String {
        switch kind {
        case .guest: return "person.2.fill"
        case .iot: return "dot.radiowaves.left.and.right"
        default: return "square.stack.3d.up.fill"
        }
    }

    private var vizPillText: String {
        guard hasNet else { return "未创建" }
        guard isOn else { return "已关闭" }
        if kind == .iot {
            return liveBandShort.isEmpty ? "广播中" : liveBandShort + " 广播中"
        }
        return "广播中"
    }

    @ViewBuilder
    private var heroViz: some View {
        switch kind {
        case .guest:
            GuestIsolationHero(isOn: isOn,
                               created: hasNet,
                               clients: group?.clients ?? 0,
                               bands: liveBandShort,
                               supported: supportedBands)
        case .iot:
            IotCoverageHero(isOn: isOn,
                            clients: iotOnlineCount,
                            bandTag: iotBandTag,
                            onlineDevices: iotClients) {
                showIotDevices = true
            }
        default:
            MloAggregateHero(isOn: isOn,
                             model: model.routerInfo.model)
        }
    }

    private var createBands: [String] {
        let list = (group?.members.isEmpty == false ? group!.members : info.bands)
        var unique: [String] = []
        for band in list where !band.band.isEmpty && !unique.contains(band.band) {
            unique.append(band.band)
        }
        return unique
    }

    private var supportedBands: String {
        let list = (group?.members.isEmpty == false ? group!.members : info.bands)
        var unique: [String] = []
        for band in list {
            let name = wifiShortBand(band.band)
            if !name.isEmpty && !unique.contains(name) { unique.append(name) }
        }
        return unique.isEmpty ? "2.4G / 5G" : unique.joined(separator: " / ")
    }

    private var iotClients: [NetClient] {
        guard let group else { return [] }
        let ifnames = Set(group.members.map(\.ifname).filter { !$0.isEmpty })
        return info.onlineClients.filter { client in
            guard !client.wired else { return false }
            if !client.dev.isEmpty, ifnames.contains(client.dev) { return true }
            return client.netTag == "iot"
        }
    }

    private var iotOnlineCount: Int {
        guard let group else { return 0 }
        let exact = group.members.reduce(0) { $0 + $1.clients }
        return exact > 0 ? exact : iotClients.count
    }

    private var iotSharedChannel: String {
        let members = group?.members ?? []
        if let two = members.first(where: { $0.band == "2.4" }), two.channel > 0 {
            return "CH \(two.channel)"
        }
        if let hit = members.first(where: { $0.channel > 0 }) {
            return "CH \(hit.channel)"
        }
        if let main = info.bands.first(where: { $0.band == "2.4" }), main.channel > 0 {
            return "CH \(main.channel)"
        }
        return "自动"
    }

    private var liveBandShort: String {
        guard let group else { return "" }
        var names: [String] = []
        for member in group.members where member.ssidOn && !member.radioOff {
            let name = wifiShortBand(member.band)
            if !name.isEmpty && !names.contains(name) { names.append(name) }
        }
        return names.joined(separator: " · ")
    }

    private var iotBandTag: String {
        if !liveBandShort.isEmpty { return liveBandShort }
        return info.bands.first { $0.band == "2.4" }.map { wifiShortBand($0.band) } ?? "2.4G"
    }

    private var emptyMetrics: [WifiMetric] {
        switch kind {
        case .guest:
            return [WifiMetric(label: "当前状态", value: "未创建"),
                    WifiMetric(label: "支持频段", value: supportedBands),
                    WifiMetric(label: "主网隔离", value: "默认开启")]
        case .iot:
            return [WifiMetric(label: "当前状态", value: "未创建"),
                    WifiMetric(label: "建议频段", value: "2.4 GHz"),
                    WifiMetric(label: "加密兼容", value: "WPA2 优先")]
        default:
            return [WifiMetric(label: "当前状态", value: "未创建"),
                    WifiMetric(label: "聚合频段", value: "2.4G + 5G"),
                    WifiMetric(label: "推荐安全", value: "WPA3")]
        }
    }

    private var metrics: [WifiMetric] {
        guard let group, hasNet else { return emptyMetrics }

        switch kind {
        case .guest:
            return [WifiMetric(label: "访客终端", value: "\(group.clients) 台"),
                    WifiMetric(label: "开启频段", value: liveBandShort.isEmpty ? "未开启" : liveBandShort),
                    WifiMetric(label: "主网隔离", value: "已开启")]
        case .iot:
            return [WifiMetric(label: "在线设备", value: "\(iotOnlineCount) 台"),
                    WifiMetric(label: "共用信道", value: iotSharedChannel),
                    WifiMetric(label: "随机 BSSID", value: group.randomBSSID ? "已开启" : "未开启")]
        default:
            return [WifiMetric(label: "在线终端", value: "\(group.clients) 台"),
                    WifiMetric(label: "聚合链路", value: liveBandShort.isEmpty ? "2.4G · 5G" : liveBandShort),
                    WifiMetric(label: "安全标准", value: group.securityLabel.isEmpty ? "—" : group.securityLabel)]
        }
    }

    // MARK: 融合控制卡

    private var networkCard: some View {
        WifiCard(title: cardTitle, icon: KindIcon.symbol(kind), tint: tint) {
            if !hasNet {
                emptyContent
            } else if let group {
                createdContent(group)
            }
        }
    }

    private var cardTitle: String {
        guard kind == .iot, let group, !group.members.isEmpty else {
            return kind == .mlo ? "多链路操作 (MLO)" : kind.title
        }
        let live = group.members.filter { $0.ssidOn && !$0.radioOff }
        let paused = group.members.filter { $0.ssidOn }
        let list = !live.isEmpty ? live : (!paused.isEmpty ? paused : group.members)
        let bands = list
            .map { $0.bandName.replacingOccurrences(of: " ", with: "") }
            .joined(separator: " · ")
        return "IoT 网络 · " + (bands.isEmpty ? "2.4GHz" : bands)
    }

    @ViewBuilder
    private var emptyContent: some View {
        VStack(spacing: 0) {
            WifiTipBanner(text: tipText, tint: tint)

            switch kind {
            case .guest:
                WifiKvRow(label: "可选 Wi-Fi 频段", value: supportedBands)
                CardRule()
                WifiKvRow(label: "默认随机 BSSID", value: "开启")
                CardRule()
                WifiKvRow(label: "独立名称与密码", value: "与主网隔离")
            case .iot:
                WifiKvRow(label: "默认频段", value: "2.4 GHz")
                CardRule()
                WifiKvRow(label: "默认随机 BSSID", value: "开启")
                CardRule()
                WifiKvRow(label: "推荐加密方式", value: "WPA2")
            default:
                WifiKvRow(label: "Wi-Fi 频段", value: "2.4G + 5G")
                CardRule()
                WifiKvRow(label: "启用随机化的 BSSID", value: "支持开启")
                CardRule()
                WifiKvRow(label: "推荐加密方式", value: "WPA3")
            }

            let singleBandMlo = kind == .mlo && createBands.count < 2
            WifiPrimaryButton(text: addTitle, tint: WifiPalette.accent, enabled: !singleBandMlo) {
                creating = true
            }
            .padding(.top, 12)
            .padding(.bottom, 2)

            if singleBandMlo {
                Text("这台路由器只有一个频段，聚不起多链路。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .padding(.horizontal, 2)
            }
        }
    }

    private var tipText: String {
        switch kind {
        case .guest: return "为访客提供专属网络，自动隔离主网设备以保障家庭隐私。"
        case .iot: return "为智能家居提供专属 2.4 GHz 频段与兼容性更佳的安全参数。"
        default: return "Wi-Fi 7 客户端同时聚合双频信号，大幅提升速率与抗干扰能力。"
        }
    }

    private var addTitle: String {
        switch kind {
        case .guest: return "＋ 添加访客网络"
        case .iot: return "＋ 添加 IoT 网络"
        default: return "＋ 添加多链路操作 (MLO)"
        }
    }

    @ViewBuilder
    private func createdContent(_ group: WifiNetGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // 1. 头部：专属图标徽章 + SSID/精简信息 + 开关（纯展示，统一由底部「修改设置」入口编辑）
            HStack(spacing: 12) {
                groupBadge(on: group.isOn)

                VStack(alignment: .leading, spacing: 3) {
                    Text(group.ssid.isEmpty ? "未命名" : group.ssid)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(group.isOn ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text("\(group.clients) 台在线 · \(group.securityLabel) · \(group.hidden ? "已隐藏" : (group.isOn ? "广播中" : "已关闭"))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 51, height: 31)
                } else {
                    Toggle("", isOn: Binding(get: { group.isOn }, set: { setGroup($0) }))
                        .labelsHidden()
                        .blueSwitch()
                        .disabled(!group.editable)
                        .frame(width: 51)
                }
            }

            // 2. 属性微底条（无硬框，统一规整）
            HStack(spacing: 0) {
                sideSpecCell(label: kind == .mlo ? "聚合频段" : "开启频段",
                             value: liveBandShort.isEmpty ? (kind == .iot ? iotBandTag : "未开启") : liveBandShort)
                sideSpecCell(label: "随机 BSSID",
                             value: group.randomBSSID ? "已开启" : "未开启")
                sideSpecCell(label: "加密标准",
                             value: group.securityLabel)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(dark ? Color.white.opacity(0.05) : Color.primary.opacity(0.035))
            }

            // 3. 密码与快捷圆钮行
            if group.needsKey, !group.key.isEmpty {
                CardRule()

                HStack(spacing: 8) {
                    Button {
                        revealed.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                            Text(revealed ? group.key : wifiMaskedKey(group.key))
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(revealed ? Color.primary : Color.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 6) {
                        sideCircleButton(icon: revealed ? "eye.slash" : "eye",
                                         label: revealed ? "隐藏密码" : "显示密码") {
                            revealed.toggle()
                        }
                        sideCircleButton(icon: copied ? "checkmark" : "doc.on.doc",
                                         tint: copied ? WifiPalette.liveInk : .secondary,
                                         label: "复制密码") {
                            copyKeyWithFeedback(group.key, label: group.ssid)
                        }
                        sideCircleButton(icon: "qrcode", label: "Wi-Fi 二维码") {
                            qrTarget = WifiQrPayload(ssid: group.ssid,
                                                     key: group.key,
                                                     security: group.securityLabel,
                                                     hidden: group.hidden,
                                                     bandLabel: kind == .mlo ? "多链路 (MLO)" : cardTitle)
                        }
                    }
                }
            }

            // 4. 底部并排双动作按钮（与主网络卡完全同一套组件）
            HStack(spacing: 10) {
                WifiCardActionButton(title: "修改设置",
                                     tint: tint,
                                     ink: ink,
                                     enabled: group.editable && !busy) {
                    editingGroup = group
                }

                WifiCardActionButton(title: "移除网络",
                                     tint: danger,
                                     ink: danger,
                                     enabled: group.editable && !busy) {
                    onConfirmDelete(group)
                }
            }
            .padding(.top, 2)
        }
    }

    private func groupBadge(on: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return ZStack {
            shape.fill(on
                       ? tint.opacity(dark ? 0.18 : 0.10)
                       : Color.primary.opacity(dark ? 0.06 : 0.045))
            shape.strokeBorder(on
                               ? tint.opacity(dark ? 0.30 : 0.22)
                               : Color.primary.opacity(dark ? 0.12 : 0.08),
                               lineWidth: 0.7)
            Image(systemName: KindIcon.symbol(kind))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(on ? ink : Color.secondary)
        }
        .frame(width: 42, height: 42)
    }

    private func sideSpecCell(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 12.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sideCircleButton(icon: String,
                                  tint: Color = .secondary,
                                  label: String,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(dark ? 0.09 : 0.05), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: 写操作

    private func copyKeyWithFeedback(_ key: String, label: String) {
        UIPasteboard.general.string = key
        model.notice = Notice(kind: .ok, title: "密码已复制", detail: label)
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }

    private func setGroup(_ on: Bool) {
        guard let group, !busy else { return }
        busy = true
        errorText = nil
        Task {
            let problem = await model.setWifiGroup(group, on: on)
            busy = false
            if let problem {
                errorText = problem
                model.notice = Notice(kind: .fail, title: "没切换成功", detail: problem)
            } else {
                await model.manualRefresh()
            }
        }
    }
}

// MARK: - 访客隔离现代英雄视觉

private struct GuestIsolationHero: View {
    @Environment(\.colorScheme) private var colorScheme
    let isOn: Bool
    let created: Bool
    let clients: Int
    let bands: String
    let supported: String

    private var dark: Bool { colorScheme == .dark }
    private var tint: Color { WifiPalette.accent }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                heroNode(icon: "person.2.fill",
                         title: "访客终端",
                         sub: "\(clients) 台",
                         emphasis: false)

                flowLine(active: isOn)

                heroNode(icon: "lock.shield.fill",
                         title: "内网隔离",
                         sub: "禁止互访",
                         emphasis: true)

                flowLine(active: isOn)

                heroNode(icon: "globe",
                         title: "互联网",
                         sub: "仅通外网",
                         emphasis: false)
            }
            .padding(.horizontal, 4)

            Text(caption)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isOn ? WifiPalette.ink : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    (isOn ? tint : Color.primary).opacity(dark ? 0.14 : 0.06),
                    in: Capsule()
                )
        }
    }

    private var caption: String {
        if !created {
            return "尚未启用访客网络 · 支持 \(supported)"
        }
        if isOn {
            return "访客与家庭内网完全隔离 · 频段 \(bands.isEmpty ? "已开启" : bands)"
        }
        return "访客网络已创建 · 当前暂停广播"
    }

    private func heroNode(icon: String, title: String, sub: String, emphasis: Bool) -> some View {
        let size: CGFloat = emphasis ? 52 : 44
        return VStack(spacing: 5) {
            ZStack {
                Circle()
                    .fill(emphasis
                          ? tint.opacity(isOn ? (dark ? 0.24 : 0.15) : 0.07)
                          : Color.primary.opacity(dark ? 0.08 : 0.05))
                if emphasis && isOn {
                    Circle()
                        .strokeBorder(tint.opacity(0.42), lineWidth: 1)
                }
                Image(systemName: icon)
                    .font(.system(size: emphasis ? 20 : 17, weight: .semibold))
                    .foregroundStyle(emphasis
                                     ? (isOn ? WifiPalette.ink : Color.secondary)
                                     : (isOn ? tint : Color.secondary))
            }
            .frame(width: size, height: size)

            VStack(spacing: 1) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isOn ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Text(sub)
                    .font(.system(size: 10))
                    .foregroundStyle(emphasis && isOn ? WifiPalette.ink : Color.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func flowLine(active: Bool) -> some View {
        GeometryReader { geo in
            Path { path in
                let y = geo.size.height / 2
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: geo.size.width, y: y))
            }
            .stroke(
                active ? tint.opacity(0.75) : Color.secondary.opacity(0.30),
                style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: active ? [] : [3, 3])
            )
        }
        .frame(width: 26, height: 12)
        .padding(.bottom, 22)
    }
}

// MARK: - IoT 径向波纹与设备视觉

private struct IotCoverageHero: View {
    @Environment(\.colorScheme) private var colorScheme
    let isOn: Bool
    let clients: Int
    let bandTag: String
    let onlineDevices: [NetClient]
    let onShowAll: () -> Void

    private var dark: Bool { colorScheme == .dark }
    private var tint: Color { WifiPalette.iot }
    private var ink: Color { WifiPalette.iotInk }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                IotSignalWave(tint: isOn ? tint : Color.secondary, active: isOn)
                Text(isOn ? bandTag : "IoT")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(isOn ? ink : Color.secondary)
            }
            .frame(width: 78, height: 78)

            VStack(alignment: .leading, spacing: 6) {
                if onlineDevices.isEmpty {
                    if clients > 0 {
                        Button(action: onShowAll) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(WifiPalette.live)
                                    .frame(width: 6.5, height: 6.5)
                                Text("\(clients) 台智能设备在线")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                            .background {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(dark ? Color.white.opacity(0.06) : Color.primary.opacity(0.035))
                            }
                            .cardTapShape(radius: 11)
                        }
                        .buttonStyle(.plain)
                    } else {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isOn ? tint : Color.secondary.opacity(0.45))
                                .frame(width: 6.5, height: 6.5)
                            Text(isOn ? "等待智能设备接入" : "IoT 网络未广播")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(isOn ? Color.primary : Color.secondary)
                                .lineLimit(1)
                        }
                        Text("独立 2.4 GHz 广覆盖通道，兼容低功耗传感器与老款家电")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if onlineDevices.count == 1 && clients <= 1, let single = onlineDevices.first {
                    Button(action: onShowAll) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(WifiPalette.live)
                                    .frame(width: 6, height: 6)
                                Text(single.displayName)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }

                            Text(singleSubline(single))
                                .font(.system(size: 11.5))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.leading, 12)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(dark ? Color.white.opacity(0.06) : Color.primary.opacity(0.035))
                        }
                        .cardTapShape(radius: 12)
                    }
                    .buttonStyle(.plain)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(onlineDevices.prefix(2))) { device in
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(WifiPalette.live)
                                    .frame(width: 6, height: 6)
                                Text(device.displayName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                if !device.iface.isEmpty {
                                    Text(device.iface)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(dark ? Color.white.opacity(0.06) : Color.primary.opacity(0.035))
                            }
                        }

                        Button(action: onShowAll) {
                            HStack(spacing: 4) {
                                Text("查看全部 \(max(clients, onlineDevices.count)) 台设备")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(ink)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(tint.opacity(dark ? 0.18 : 0.11), in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func singleSubline(_ device: NetClient) -> String {
        let addr = device.ip.isEmpty ? device.mac : device.ip
        let tag = device.iface.isEmpty ? bandTag : device.iface
        return addr.isEmpty ? tag : "\(addr) · \(tag)"
    }
}

private struct IotSignalWave: View {
    let tint: Color
    let active: Bool

    var body: some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radii: [CGFloat] = [34, 24.5, 16]
            let opacities: [Double] = active ? [0.16, 0.28, 0.48] : [0.08, 0.14, 0.22]

            for (idx, radius) in radii.enumerated() {
                let rect = CGRect(x: center.x - radius, y: center.y - radius,
                                  width: radius * 2, height: radius * 2)
                if idx == 0 {
                    ctx.fill(Path(ellipseIn: rect), with: .color(tint.opacity(active ? 0.06 : 0.03)))
                }
                ctx.stroke(Path(ellipseIn: rect),
                           with: .color(tint.opacity(opacities[idx])),
                           style: StrokeStyle(lineWidth: idx == 2 ? 1.5 : 1.1))
            }

            let core: CGFloat = 15
            let coreRect = CGRect(x: center.x - core, y: center.y - core, width: core * 2, height: core * 2)
            ctx.fill(Path(ellipseIn: coreRect), with: .color(tint.opacity(active ? 0.18 : 0.09)))
        }
    }
}

// MARK: - Wi-Fi 7 MLO 光轨汇聚视觉

private struct MloAggregateHero: View {
    @Environment(\.colorScheme) private var colorScheme
    let isOn: Bool
    let model: String

    private var dark: Bool { colorScheme == .dark }
    private var tint: Color { WifiPalette.accent }

    private var shortModel: String {
        var text = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "Wi-Fi 7" }
        for prefix in ["GL.iNet ", "GL.iNet", "gl.inet ", "glinet "] {
            if text.lowercased().hasPrefix(prefix.lowercased()) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return text.isEmpty ? "Wi-Fi 7" : text
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 4) {
                RouterModelGlyph(width: 54, tint: isOn ? tint : Color.secondary)
                Text(shortModel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .multilineTextAlignment(.center)
            }
            .frame(width: 82)

            ZStack {
                MloCurveConnector(active: isOn, tint: tint)

                VStack {
                    HStack {
                        Text("5 GHz")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(isOn ? WifiPalette.ink : Color.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tint.opacity(isOn ? 0.14 : 0.06), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                    HStack {
                        Text("2.4 GHz")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(dark ? 0.08 : 0.05), in: Capsule())
                        Spacer()
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 58)

            VStack(spacing: 1) {
                Text("Wi-Fi 7")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(isOn ? WifiPalette.ink.opacity(0.85) : Color.secondary)
                Text("MLO")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(isOn ? WifiPalette.ink : Color.secondary)
            }
            .frame(width: 62, height: 58)
            .background {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(isOn
                          ? tint.opacity(dark ? 0.20 : 0.12)
                          : Color.primary.opacity(dark ? 0.06 : 0.04))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(isOn
                                  ? tint.opacity(0.40)
                                  : Color.primary.opacity(0.12),
                                  lineWidth: 0.9)
            }
        }
    }
}

private struct MloCurveConnector: View {
    let active: Bool
    let tint: Color

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let midY = h / 2
            let startX: CGFloat = 54
            let endX = w - 4

            guard endX > startX else { return }

            let upperStart = CGPoint(x: startX, y: 12)
            let lowerStart = CGPoint(x: startX, y: h - 12)
            let target = CGPoint(x: endX, y: midY)

            var upper = Path()
            upper.move(to: upperStart)
            upper.addCurve(
                to: target,
                control1: CGPoint(x: startX + (endX - startX) * 0.52, y: upperStart.y),
                control2: CGPoint(x: endX - (endX - startX) * 0.35, y: midY)
            )

            var lower = Path()
            lower.move(to: lowerStart)
            lower.addCurve(
                to: target,
                control1: CGPoint(x: startX + (endX - startX) * 0.52, y: lowerStart.y),
                control2: CGPoint(x: endX - (endX - startX) * 0.35, y: midY)
            )

            let dash: [CGFloat] = active ? [] : [3, 3]
            ctx.stroke(upper,
                       with: .color(active ? tint : Color.secondary.opacity(0.35)),
                       style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: dash))
            ctx.stroke(lower,
                       with: .color(active ? tint.opacity(0.55) : Color.secondary.opacity(0.25)),
                       style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: dash))

            ctx.fill(Path(ellipseIn: CGRect(x: target.x - 3, y: target.y - 3, width: 6, height: 6)),
                     with: .color(active ? tint : Color.secondary.opacity(0.4)))
        }
    }
}


// MARK: - 统一卡片底部动作按钮与 IoT 设备清单弹窗

/// 无线卡片底部统一动作按钮（高 42、圆角 13、13.5 半粗，主网络与访客 / IoT / MLO 全部共用）。
struct WifiCardActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    var tint: Color = WifiPalette.accent
    var ink: Color = WifiPalette.ink
    var enabled: Bool = true
    let action: () -> Void

    private var dark: Bool { colorScheme == .dark }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(enabled ? ink : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(enabled
                              ? tint.opacity(dark ? 0.16 : 0.10)
                              : Color.primary.opacity(0.05))
                }
                .cardTapShape(radius: 13)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// IoT 在线设备完整列表弹窗（支持单台至多台设备的清晰查看）。
private struct IotDevicesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let devices: [NetClient]
    let totalCount: Int
    let bandTag: String

    private var tint: Color { WifiPalette.iot }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: UI.cardSpacing) {
                    HStack(spacing: 10) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(tint)
                        Text("共 \(max(totalCount, devices.count)) 台设备在线")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer(minLength: 8)
                        WifiPill(text: bandTag, tone: .iot)
                    }
                    .cardSurface()

                    if devices.isEmpty {
                        WifiCard(title: "设备列表", icon: "cpu", tint: tint) {
                            Text("已检测到设备关联至 IoT 网络，但路由器尚未返回详细 IP 列表，请稍后刷新查看。")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.vertical, 4)
                        }
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                                if index > 0 { CardRule() }
                                deviceRow(device)
                            }
                        }
                        .cardSurface()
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
            .navigationTitle("IoT 在线设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .navBarTint()
                }
            }
        }
    }

    private func deviceRow(_ device: NetClient) -> some View {
        HStack(spacing: 11) {
            ClientBadgeIcon(client: device, tint: tint, size: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(WifiPalette.live)
                        .frame(width: 6, height: 6)
                    Text(device.displayName)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Text(detailLine(device))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ClientMetricColumn(client: device)
        }
        .padding(.vertical, 9)
    }

    private func detailLine(_ device: NetClient) -> String {
        var parts: [String] = []
        if !device.ip.isEmpty { parts.append(device.ip) }
        if !device.mac.isEmpty { parts.append(device.mac.uppercased()) }
        return parts.isEmpty ? (device.iface.isEmpty ? bandTag : device.iface) : parts.joined(separator: " · ")
    }
}
