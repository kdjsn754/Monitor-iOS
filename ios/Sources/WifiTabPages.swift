import SwiftUI
import UIKit

/// 无线页的四类网络分屏。
///
/// ## v3.6.0：整页从「卡片堆叠」改成「通栏色带」
///
/// 用户在 v3.5.3 之后连着说「无线页真的太丑了，布局很丑，还有顶部的那些数据图很丑，
/// 做一版不是规规矩矩的方格子布局」——否掉的是**骨架**，不是配色。旧版从上到下是
/// 三张等高圆角卡片（频谱卡 / 主网络卡 / 无线配置卡），每张都是「标题 + 边框 + 内容」，
/// 顶部那张数据图还是三个梯形塞在一个灰底方框里。看过去就是三个方盒子。
///
/// 这一版把卡片全部拆掉，换成**横向撑满屏幕的色带**：
///
/// | 页 | 色带 | 色带里放什么 | 白区放什么 |
/// | --- | --- | --- | --- |
/// | 主网络 | 5G 实底蓝、2.4G 淡底蓝，一频段一条 | 频段标签、SSID、加密、波形、密码 | 三格读数、无线配置 |
/// | 访客 | 蓝，实底 | 组名、SSID、加密、波形、密码 | 三格读数、网络设置、删除 |
/// | IoT | 青，实底 | 同上 | 同上 |
/// | 多链路 | 蓝，未创建时压灰 | 未创建态 | 三格读数、添加按钮 |
///
/// 四条硬规矩（改之前先读）：
///
/// 1. **一页只有一族主色**。主网络/访客/多链路走蓝，IoT 走青。2.4G 用**同色系浅底**，
///    不再给第二支色相——v3.4.1 那版蓝青同屏、一页五色的教训还在。
/// 2. **同页只给一条实底色带**：排序后第一条在广播的频段（最快的那个）用实底，
///    其余用淡底。两条实底并排会互相抢。
/// 3. **说明性小字一律不写**。行描述、分组脚注、页头副标题、功能解释段全部不要，
///    一行只放标题，要表态就把当前值放右边（用户 2026-11-30）。
/// 4. **色带里的开关是自绘的**（`WifiBandSwitch`）。系统 `Toggle` 的开启轨道是主色蓝，
///    压在蓝底上等于没画。
///
/// **能不能改得动，靠的是通道不是界面**：所有写入都走 `AppModel` 的
/// `setBandEnabled` / `saveBand` / `setWifiGroup` / `saveRadioSettings`，写完回读 `uci`，
/// 对得上才算成功。这一版只动视图层，一个写入口都没改。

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
    /// 淡蓝色带上的主文字（#0B4A9E / 亮蓝）。
    ///
    /// 浅色模式下 `ink`（#0066D6）压在浅蓝底上会「发飘」——24pt 的 SSID 看着比实际细。
    /// 淡底色带上的字统一用这一档更深、更实的蓝，跟实底那条的白字对齐重量。
    static var inkDeep: Color { wifiTone((0.043, 0.290, 0.620), (0.39, 0.71, 1.00)) }
}

// MARK: - 小工具

/// `2.4` → `2.4G`，`S1G` → `Sub-1G`。四个页面共用。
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

/// 密码只显示圆点，长度也统一 8 个——太长的圆点会挤掉右边的「复制」。
func wifiMaskedKey(_ key: String) -> String {
    key.isEmpty ? "未设置" : "••••••••"
}

// MARK: - 色带基件

/// 色带底色，整页只有这三档。`Equatable` 是显式声明的：色带里到处在比
/// `tone == .solid`，不写死一次以后有人给 case 加上关联值就会全片报错。
enum WifiBandTone: Equatable {
    /// 主色实底：同页最快的那个频段、正在广播的那一组。
    case solid
    /// 主色淡底：同页的第二、第三条。
    case soft
    /// 中性灰：关掉的频段、还没创建的网络。
    case muted

    /// 色带上的主文字（SSID、组名、频段名）。
    func headline(_ ink: Color) -> Color {
        switch self {
        case .solid: return .white
        case .soft: return WifiPalette.inkDeep
        case .muted: return .secondary
        }
    }

    /// 色带上的次文字（标签、密码前缀）。
    func sub(_ ink: Color) -> Color {
        switch self {
        case .solid: return Color.white.opacity(0.76)
        case .soft: return WifiPalette.inkDeep.opacity(0.72)
        case .muted: return Color.secondary.opacity(0.85)
        }
    }

    /// 小胶囊的底色。
    func capsuleFill(_ tint: Color) -> Color {
        switch self {
        case .solid: return Color.white.opacity(0.20)
        case .soft: return tint.opacity(0.14)
        case .muted: return Color.primary.opacity(0.06)
        }
    }

    /// 小胶囊的字色。
    func capsuleInk(_ ink: Color) -> Color {
        switch self {
        case .solid: return Color.white.opacity(0.95)
        case .soft: return WifiPalette.inkDeep
        case .muted: return .secondary
        }
    }

    /// 波形的颜色。实底上只能用白，否则蓝底蓝字看不出形状。
    func waveInk(_ ink: Color) -> Color {
        switch self {
        case .solid: return .white
        case .soft: return ink
        case .muted: return Color.secondary
        }
    }

    var waveOpacity: Double {
        switch self {
        case .solid: return 0.40
        case .soft: return 0.28
        case .muted: return 0.22
        }
    }
}

/// 通栏色带：横向撑满屏幕、左右不留白，内容自己带 18 的内衬。
///
/// `decor` 是压在底上的淡纹（访客的三节点、IoT 的波纹、MLO 的双频汇聚），
/// 走 `background` 层，永远不参与命中测试；`watermark` 是右下角那颗巨大的频段名。
struct WifiHeroBand<Content: View, Decor: View>: View {
    let tone: WifiBandTone
    let tint: Color
    let ink: Color
    let watermark: String
    let decor: Decor
    let content: Content

    @Environment(\.colorScheme) private var colorScheme

    init(tone: WifiBandTone,
         tint: Color = WifiPalette.accent,
         ink: Color = WifiPalette.ink,
         watermark: String = "",
         @ViewBuilder decor: () -> Decor,
         @ViewBuilder content: () -> Content) {
        self.tone = tone
        self.tint = tint
        self.ink = ink
        self.watermark = watermark
        self.decor = decor()
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, 14)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { backdrop }
            .clipShape(Rectangle())
    }

    /// 水印在 `background` 层、不在 `overlay` 层。
    ///
    /// v3.6.0 一开始走的是 `.overlay(alignment: .bottomTrailing)`，结果是那颗 90pt 的
    /// 白色大字**压**在密码行的眼睛 / 复制 / 二维码上面——水印本该是底纹，压住可点区域
    /// 就变成一块脏东西。现在跟 `decor` 同一层，永远在内容下面。
    private var backdrop: some View {
        ZStack(alignment: .bottomTrailing) {
            base
            decor
                .opacity(tone == .solid ? 0.26 : 0.18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .padding(.trailing, -10)
                .allowsHitTesting(false)
            mark
                .padding(.trailing, 2)
                .allowsHitTesting(false)
        }
    }

    /// 三档底色。**只在顶端压一层极轻的白**，不往底部叠黑、也不让淡底往透明走。
    ///
    /// v3.6.0 第一版给实底压了「白 13% → 黑 4.5%」的对角渐变，浅色模式下底部发灰，
    /// 看着像一块脏蓝；淡底更是从 14% 一路落到 4.5%，右下角几乎等于白底，2.4G 那条
    /// 色带在真机上基本「化」进白区了——用户装上后说「跟预览图完全两码事」，
    /// 主要就是这一条。现在两条都是接近平涂的直落渐变，底部仍有颜色。
    @ViewBuilder
    private var base: some View {
        let dark = colorScheme == .dark
        switch tone {
        case .solid:
            ZStack {
                tint
                LinearGradient(colors: [Color.white.opacity(0.09),
                                        Color.white.opacity(0.0)],
                               startPoint: .top,
                               endPoint: .bottom)
            }
        case .soft:
            LinearGradient(colors: [tint.opacity(dark ? 0.26 : 0.150),
                                    tint.opacity(dark ? 0.20 : 0.120)],
                           startPoint: .top,
                           endPoint: .bottom)
        case .muted:
            LinearGradient(colors: [Color.primary.opacity(dark ? 0.09 : 0.055),
                                    Color.primary.opacity(dark ? 0.07 : 0.042)],
                           startPoint: .top,
                           endPoint: .bottom)
        }
    }

    @ViewBuilder
    private var mark: some View {
        if !watermark.isEmpty {
            Text(watermark)
                .font(.system(size: markSize, weight: .black, design: .rounded))
                .kerning(-3)
                .foregroundStyle(markColor)
        }
    }

    /// 字符越多字号越小，否则 `2.4G` 会撑出屏幕。
    ///
    /// **别往回调大**：v3.6.0 首版是 90/78/62，`5G` 那颗水印在 393pt 宽的机器上高 90pt、
    /// 宽一百多 pt，差不多占了色带右下角半张卡，用户第一眼看到的就是一块白色大字。
    /// 现在压到 58/52/44，尺寸跟预览图那一版（约 60pt）对上了。
    private var markSize: CGFloat {
        switch watermark.count {
        case 0...2: return 58
        case 3: return 52
        default: return 44
        }
    }

    private var markColor: Color {
        switch tone {
        case .solid: return Color.white.opacity(0.13)
        case .soft: return ink.opacity(0.06)
        case .muted: return Color.primary.opacity(0.045)
        }
    }
}

extension WifiHeroBand where Decor == EmptyView {
    init(tone: WifiBandTone,
         tint: Color = WifiPalette.accent,
         ink: Color = WifiPalette.ink,
         watermark: String = "",
         @ViewBuilder content: () -> Content) {
        self.init(tone: tone,
                  tint: tint,
                  ink: ink,
                  watermark: watermark,
                  decor: { EmptyView() },
                  content: content)
    }
}

/// 色带上的小胶囊：加密方式、信道、频宽、台数。
struct WifiBandPill: View {
    let text: String
    var icon: String = ""
    let tone: WifiBandTone
    var tint: Color = WifiPalette.accent
    var ink: Color = WifiPalette.ink

    var body: some View {
        HStack(spacing: 3) {
            if !icon.isEmpty {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .bold))
            }
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tone.capsuleInk(ink))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background { Capsule().fill(tone.capsuleFill(tint)) }
    }
}

/// 色带上的开关。系统 `Toggle` 的开启轨道是主色蓝，压在蓝底上等于没画。
struct WifiBandSwitch: View {
    let on: Bool
    let tone: WifiBandTone
    var tint: Color = WifiPalette.accent

    private let w: CGFloat = 48
    private let h: CGFloat = 29

    var body: some View {
        Capsule()
            .fill(track)
            .frame(width: w, height: h)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle()
                    .fill(knob)
                    .frame(width: h - 4.5, height: h - 4.5)
                    .padding(2.25)
                    .shadow(color: .black.opacity(0.16), radius: 1.5, y: 0.5)
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: on)
    }

    private var track: Color {
        if on {
            return tone == .solid ? Color.white.opacity(0.94) : tint
        }
        return tone == .solid ? Color.white.opacity(0.22) : Color.primary.opacity(0.14)
    }

    private var knob: Color {
        if on {
            return tone == .solid ? tint : .white
        }
        return tone == .solid ? Color.white.opacity(0.92) : Color.white
    }
}

/// 色带底部那条波形。**纯装饰**：不接任何采集，也不随轮询抖动
/// （每 2 秒跳一下会像在报错）。两端收窄成一点，中间最宽。
struct WifiBandWave: View {
    let tint: Color
    var opacity: Double = 0.4

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            Path { path in
                guard w > 2, h > 2 else { return }
                let steps = 96
                for i in 0...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let envelope = sin(t * .pi)
                    let y = h / 2
                        + sin(t * .pi * 5.2) * h * 0.33 * envelope
                        + sin(t * .pi * 10.6 + 1.2) * h * 0.13 * envelope
                    let point = CGPoint(x: t * w, y: y)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
            .stroke(tint.opacity(opacity),
                    style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
        }
    }
}

/// 色带上的密码行：密码、眼睛、复制、二维码。
struct WifiBandKeyRow: View {
    let key: String
    let revealed: Bool
    let tone: WifiBandTone
    var tint: Color = WifiPalette.accent
    var ink: Color = WifiPalette.ink
    let onReveal: () -> Void
    let onCopy: () -> Void
    var onShare: (() -> Void)? = nil

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 10) {
            Text("密码")
                .font(.system(size: 11.5))
                .foregroundStyle(tone.sub(ink))

            Text(revealed ? key : wifiMaskedKey(key))
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tone.headline(ink).opacity(0.94))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            iconButton(systemName: revealed ? "eye.slash" : "eye", action: onReveal)

            Button {
                onCopy()
                copied = true
                resetTask?.cancel()
                resetTask = Task {
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    guard !Task.isCancelled else { return }
                    copied = false
                }
            } label: {
                Text(copied ? "已复制" : "复制")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(tone == .solid ? Color.white : ink)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onShare {
                iconButton(systemName: "qrcode", action: onShare)
            }
        }
        .padding(.top, 2)
        .onDisappear { resetTask?.cancel() }
    }

    private func iconButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tone.headline(ink).opacity(0.82))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 行与读数

/// 一格读数：标签 11 三级灰、值 15 半粗、副行 11 三级灰。
struct WifiMetric: Identifiable {
    let label: String
    let value: String
    var sub: String? = nil

    var id: String { label }
}

/// 白区顶上那排三格读数：没有底色、没有边框，三列文本贴着页边。
struct WifiMetrics: View {
    let items: [WifiMetric]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.label)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)

                    Text(item.value)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)

                    if let sub = item.sub, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// 白区里「名 — 值」的一行。
struct WifiLineRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 15))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, UI.pagePadding)
        .padding(.vertical, 11)
    }
}

/// 白区里可点的一行（右侧带箭头）。
struct WifiNavRow: View {
    let label: String
    let value: String
    let detail: String
    var highlighted = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    if !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(highlighted ? WifiPalette.amber : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }

                Spacer(minLength: 6)

                Text(value)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 整宽实底按钮（未创建态的「添加」）。
struct WifiWideButton: View {
    let text: String
    var tint: Color = WifiPalette.accent
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(enabled ? Color.white : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(enabled ? tint : Color.primary.opacity(0.08))
                }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

// MARK: - 主网络页

/// 主网络：一频段一条通栏色带，白区放整页读数与无线配置。
struct WifiMainPage: View {
    @Environment(AppModel.self) private var model: AppModel
    @Binding var busyBands: Set<String>
    @Binding var externalError: String?
    let onConfirmClose: (WifiBandInfo) -> Void

    @State private var editingBand: WifiBandInfo?
    @State private var editingRadio: WifiBandInfo?
    @State private var qrTarget: WifiQrPayload?
    @State private var revealed: Set<String> = []
    @State private var errorText: String?

    private var info: NetworkInfo { model.network }

    /// 按实机的顺序摆：6 GHz → 5 GHz → 2.4 GHz。
    ///
    /// `info.bands` 本身是 2.4 → 5 → 6（网络页的拓扑也用这个顺序），但官方无线页
    /// 把最快的频段放最上面，照它来。只影响这一页的显示，不动 `info.bands`。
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

    /// 同页只给一条实底色带：排序后第一条真正在广播的（最快的那段）。
    private var solidBandID: String? {
        bands.first { $0.ssidOn && !$0.radioOff }?.id
    }

    /// 读数第三格要报的那一段：优先「在广播且有设备在连」的，其次任意在广播的，
    /// 最后才退回第一段（全关时总得显示点什么）。
    private var powerBand: WifiBandInfo? {
        let live = bands.filter { $0.ssidOn && !$0.radioOff }
        if let busy = live.max(by: { $0.clients < $1.clients }) { return busy }
        return bands.first
    }

    /// 主网里第一台在线设备，读数第一格的副行要报它的名字。
    ///
    /// **按网口认，不按「第一台不是有线的」认**：`gl-clients` 的 `dev` 就是设备挂的
    /// 那一个 VAP（`rai0` / `ra1`…），访客手机与 IoT 设备挂的是同一台机器的别的 VAP。
    /// 以前取第一台无线设备，主网络下面报出来的名字经常是访客的手机。
    private var firstClient: NetClient? {
        let online = info.onlineClients.filter { !$0.wired }
        let live = bands.filter { $0.ssidOn && !$0.radioOff }
        let ifnames = Set(live.map(\.ifname).filter { !$0.isEmpty })
        if !ifnames.isEmpty, let hit = online.first(where: { !$0.dev.isEmpty && ifnames.contains($0.dev) }) {
            return hit
        }
        // 这台固件没有 `dev`，只能按「网络归属 + 频段标签」两条一起对：
        // 先要求 `netTag == main`，否则 2.4G 的粗标签会把 IoT / 访客的设备也放进来。
        let tags = Set(live.map { wifiShortBand($0.band) })
        if let hit = online.first(where: { $0.netTag == "main" && tags.contains($0.iface) }) {
            return hit
        }
        return online.first { $0.netTag == "main" }
    }

    /// 中继正在用的那个频段。改它的信道 / 频宽等于把上级连接掐掉，官方在界面上锁住。
    private var repeaterLockedBand: String {
        guard info.uplink == .repeater else { return "" }
        let raw = info.repeater.lockBand.lowercased()
        if raw.hasPrefix("2") { return "2.4" }
        if raw.hasPrefix("5") { return "5" }
        if raw.hasPrefix("6") { return "6" }
        // 没锁频段时按上级信道推断：14 以上只可能是 5G。
        if let channel = Int(info.upstreamChannel), channel > 0 {
            return channel > 14 ? "5" : "2.4"
        }
        return ""
    }

    private func isRepeaterLocked(_ band: WifiBandInfo) -> Bool {
        !repeaterLockedBand.isEmpty && band.band == repeaterLockedBand
    }

    private var offBandNames: [String] {
        bands.filter { !($0.ssidOn && !$0.radioOff) }.map { wifiShortBand($0.band) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(bands) { band in
                    hero(band)
                }
                restingArea
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 底栏是浮在内容上的玻璃条：不留这一截，最后一行会被它盖住。
            .padding(.bottom, 44)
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

    // MARK: 色带

    private func hero(_ band: WifiBandInfo) -> some View {
        let on = band.ssidOn && !band.radioOff
        let tone: WifiBandTone = on ? (band.id == solidBandID ? .solid : .soft) : .muted
        let ink = WifiPalette.ink

        return WifiHeroBand(tone: tone, watermark: wifiShortBand(band.band)) {
            VStack(alignment: .leading, spacing: 0) {
                // ① 频段名 + 参数胶囊 + 开关
                HStack(spacing: 5) {
                    Text(wifiShortBand(band.band))
                        .font(.system(size: 12.5, weight: .bold))
                        .kerning(0.4)
                        .foregroundStyle(tone.headline(ink))

                    WifiBandPill(text: channelChip(band), tone: tone)
                    if !band.width.isEmpty {
                        WifiBandPill(text: band.width + "MHz", tone: tone)
                    }
                    WifiBandPill(text: wifiStandard(band), tone: tone)

                    Spacer(minLength: 6)

                    switchControl(band, tone: tone, on: on)
                }
                .padding(.bottom, 8)

                // ② SSID（点开只改这一段）
                Button {
                    if band.editable { editingBand = band }
                } label: {
                    HStack(spacing: 6) {
                        Text(band.ssid.isEmpty ? "未命名" : band.ssid)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(tone.headline(ink))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .minimumScaleFactor(0.55)

                        Spacer(minLength: 0)

                        if band.editable {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(tone.sub(ink).opacity(0.6))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!band.editable)
                .padding(.bottom, 6)

                // ③ 显示 / 加密 / 台数 / 中继锁定
                HStack(spacing: 5) {
                    if on {
                        WifiBandPill(text: band.hidden ? "隐藏" : "显示", tone: tone, ink: ink)
                    } else {
                        WifiBandPill(text: band.radioOff ? "射频已关" : "已关闭", tone: tone, ink: ink)
                    }
                    WifiBandPill(text: band.securityLabel, tone: tone, ink: ink)
                    WifiBandPill(text: "\(band.clients) 台", tone: tone, ink: ink)
                    if on, isRepeaterLocked(band) {
                        WifiBandPill(text: "中继锁定", icon: "lock.fill", tone: tone, ink: ink)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.bottom, on ? 8 : 0)

                // ④ 密码
                // 主网络色带里**不画任何图表**：这一页要的是「一条色带就是一段网络」，
                // 折线、梯形、刻度都算在「顶部的数据图很丑」那一类里（用户 2026-12-01
                // 看到第一版色带里那条折线后直接说「主网络这个折线去掉」）。
                if let key = keyFor(band) {
                    WifiBandKeyRow(key: key,
                                   revealed: revealed.contains(band.id),
                                   tone: tone,
                                   tint: WifiPalette.accent,
                                   ink: ink,
                                   onReveal: { toggleReveal(band.id) },
                                   onCopy: { copy(key, label: band.ssid) },
                                   onShare: {
                                       qrTarget = WifiQrPayload(ssid: band.ssid,
                                                                key: key,
                                                                security: band.securityLabel,
                                                                hidden: band.hidden,
                                                                bandLabel: band.bandName)
                                   })
                }
            }
        }
    }

    /// 胶囊里报的信道：「自动」时也把实测落点带出来，否则用户以为信道没定。
    private func channelChip(_ band: WifiBandInfo) -> String {
        let pinned = band.channelMode.isEmpty || band.channelMode == "auto"
        if pinned {
            return band.channel > 0 ? "CH \(band.channel)" : "自动"
        }
        return "CH \(band.channelMode)"
    }

    @ViewBuilder
    private func switchControl(_ band: WifiBandInfo, tone: WifiBandTone, on: Bool) -> some View {
        if busyBands.contains(band.id) {
            ProgressView()
                .controlSize(.small)
                .tint(tone.headline(WifiPalette.ink))
                .frame(width: 48, height: 29)
        } else {
            Button {
                setBand(band, on: !on)
            } label: {
                WifiBandSwitch(on: on, tone: tone)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!band.editable)
        }
    }

    /// 这一频段要显示的密码：成员自己的 `key`，没取到就退回整组的。
    private func keyFor(_ band: WifiBandInfo) -> String? {
        guard band.ssidOn, !band.radioOff else { return nil }
        guard WifiSecurity.match(band.encryption)?.needsKey ?? true else { return nil }
        if !band.key.isEmpty { return band.key }
        if let group = mainGroup, group.needsKey, !group.key.isEmpty { return group.key }
        return nil
    }

    // MARK: 白区

    private var restingArea: some View {
        VStack(spacing: 0) {
            WifiMetrics(items: mainMetrics)
                .padding(.horizontal, UI.pagePadding)
                .padding(.top, 16)
                .padding(.bottom, 14)

            CardRule()
                .padding(.horizontal, UI.pagePadding)

            Text("无线配置")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, UI.pagePadding)
                .padding(.top, 15)
                .padding(.bottom, 4)

            ForEach(Array(bands.enumerated()), id: \.element.id) { index, band in
                if index > 0 {
                    CardRule().padding(.horizontal, UI.pagePadding)
                }
                radioRow(band)
            }

            if let errorText {
                WifiErrorNote(text: errorText) { self.errorText = nil }
                    .padding(.horizontal, UI.pagePadding)
                    .padding(.top, 14)
            }
        }
    }

    private var mainMetrics: [WifiMetric] {
        [
            WifiMetric(label: "在线终端",
                       value: "\(clientCount) 台",
                       sub: firstClient.map { clientCount > 1 ? "\($0.displayName) 等" : $0.displayName }
                           ?? (clientCount > 0 ? "主网已连入" : "暂无设备")),
            WifiMetric(label: "活跃频段",
                       value: liveBands.isEmpty
                           ? "已关闭"
                           : liveBands.map { wifiShortBand($0.band) }.joined(separator: " + "),
                       sub: offBandNames.isEmpty ? "全部广播中" : "\(offBandNames.joined(separator: "/")) 已关"),
            // iOS 的采集里没有 `country`（官方那格是「功率 · 地区」），
            // 这里报「功率 · 制式」——不编一个读不到的地区出来。
            WifiMetric(label: "功率 · 制式",
                       value: powerBand?.powerLabel ?? "最大",
                       sub: powerBand.map { wifiStandard($0) } ?? "—")
        ]
    }

    /// 信道 / 频宽 / 发射功率挂在 radio 段上，这一频段的**所有**网络共用一份。
    private func radioRow(_ band: WifiBandInfo) -> some View {
        let on = band.ssidOn && !band.radioOff
        let locked = isRepeaterLocked(band)
        return WifiNavRow(label: "\(wifiShortBand(band.band)) · \(band.channelSettingLabel)",
                          value: band.width.isEmpty ? "—" : band.width + "MHz",
                          detail: locked
                              ? "中继已锁定 · 功率 \(band.powerLabel)"
                              : "\(wifiStandard(band)) · 功率 \(band.powerLabel)",
                          highlighted: locked) {
            editingRadio = band
        }
        .disabled(!band.editable)
        .opacity(on ? 1 : 0.72)
    }

    // MARK: 写

    private func toggleReveal(_ id: String) {
        if revealed.contains(id) { revealed.remove(id) } else { revealed.insert(id) }
    }

    private func copy(_ key: String, label: String) {
        UIPasteboard.general.string = key
        model.notice = Notice(kind: .ok, title: "密码已复制", detail: label)
    }

    private func setBand(_ band: WifiBandInfo, on: Bool) {
        guard !busyBands.contains(band.id) else { return }
        // 关掉最后一个还在广播的频段 = 手机立刻掉线、也没法再连回来打开它。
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
            // 只改这一条 `wifi-iface`。以前是把整组的 `disabled` 全部重写一遍，
            // 其中「radio 关着、SSID 还开着」的频段会被算成开，顺手又给写回 0。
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

// MARK: - 访客 / IoT / 多链路

/// 一页一类附加网络：一条通栏色带 + 白区里的读数与设置。
struct WifiSidePage: View {
    @Environment(AppModel.self) private var model: AppModel

    let kind: WifiNetGroup.Kind
    @Binding var busy: Bool
    @Binding var externalError: String?
    let onConfirmDelete: (WifiNetGroup) -> Void

    @State private var editingGroup: WifiNetGroup?
    @State private var creating = false
    @State private var qrTarget: WifiQrPayload?
    @State private var revealed = false
    @State private var errorText: String?

    private var info: NetworkInfo { model.network }
    private var group: WifiNetGroup? { info.wifiGroups.first { $0.kind == kind } }
    /// 已经创建过（不是「固件预置了模板段」）。删除后要回到「＋ 添加」，
    /// 所以不能只看 `members` 在不在。
    private var hasNet: Bool { group?.isCreated == true }
    private var isOn: Bool { group?.isOn ?? false }

    private var tint: Color { kind == .iot ? WifiPalette.iot : WifiPalette.accent }
    private var ink: Color { kind == .iot ? WifiPalette.iotInk : WifiPalette.ink }
    private var danger: Color { WifiPalette.danger }

    private var heroTone: WifiBandTone {
        hasNet && isOn ? .solid : .muted
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                hero
                restingArea
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 44)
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
        .onChange(of: externalError) { _, next in
            if let next { errorText = next }
        }
    }

    // MARK: 色带

    private var hero: some View {
        let tone = heroTone
        return WifiHeroBand(tone: tone, tint: tint, ink: ink,
                            decor: { heroDecor(tone) }) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: KindIcon.symbol(kind))
                        .font(.system(size: 12, weight: .semibold))
                    Text(kind.title)
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer(minLength: 6)
                    if hasNet {
                        switchControl
                    }
                }
                .foregroundStyle(tone.headline(ink))
                .padding(.bottom, 8)

                if hasNet, let group {
                    createdHero(group, tone: tone)
                } else {
                    Text("未创建")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(tone.headline(ink))
                        .padding(.bottom, 6)

                    HStack(spacing: 5) {
                        WifiBandPill(text: supportedBands, tone: tone, tint: tint, ink: ink)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func createdHero(_ group: WifiNetGroup, tone: WifiBandTone) -> some View {
        Button {
            if group.editable { editingGroup = group }
        } label: {
            HStack(spacing: 6) {
                Text(group.ssid.isEmpty ? "未命名" : group.ssid)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(tone.headline(ink))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.55)

                Spacer(minLength: 0)

                if group.editable {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(tone.sub(ink).opacity(0.6))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!group.editable)
        .padding(.bottom, 6)

        HStack(spacing: 5) {
            WifiBandPill(text: group.hidden ? "隐藏" : "显示", tone: tone, tint: tint, ink: ink)
            WifiBandPill(text: group.securityLabel.isEmpty ? "—" : group.securityLabel,
                         tone: tone, tint: tint, ink: ink)
            if !liveBandShort.isEmpty {
                WifiBandPill(text: liveBandShort, tone: tone, tint: tint, ink: ink)
            }
            WifiBandPill(text: "\(group.clients) 台", tone: tone, tint: tint, ink: ink)
            Spacer(minLength: 0)
        }
        .padding(.bottom, 8)

        WifiBandWave(tint: tone.waveInk(ink), opacity: tone.waveOpacity)
            .frame(height: 26)
            .padding(.bottom, 5)

        if group.needsKey, !group.key.isEmpty {
            WifiBandKeyRow(key: group.key,
                           revealed: revealed,
                           tone: tone,
                           tint: tint,
                           ink: ink,
                           onReveal: { revealed.toggle() },
                           onCopy: { copyKey(group.key, label: group.ssid) },
                           onShare: {
                               qrTarget = WifiQrPayload(ssid: group.ssid,
                                                        key: group.key,
                                                        security: group.securityLabel,
                                                        hidden: group.hidden,
                                                        bandLabel: kind == .mlo ? "多链路 (MLO)" : kind.title)
                           })
        }
    }

    @ViewBuilder
    private func heroDecor(_ tone: WifiBandTone) -> some View {
        let color = tone == .solid ? Color.white : ink
        switch kind {
        case .guest:
            GuestHeroGlyph(tint: color, active: isOn)
        case .iot:
            IotHeroGlyph(tint: color, active: isOn)
        default:
            MloHeroGlyph(tint: color, active: isOn)
        }
    }

    @ViewBuilder
    private var switchControl: some View {
        if busy {
            ProgressView()
                .controlSize(.small)
                .tint(heroTone.headline(ink))
                .frame(width: 48, height: 29)
        } else {
            Button {
                setGroup(!isOn)
            } label: {
                WifiBandSwitch(on: isOn, tone: heroTone, tint: tint)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!(group?.editable ?? false))
        }
    }

    // MARK: 白区

    private var restingArea: some View {
        VStack(spacing: 0) {
            WifiMetrics(items: metrics)
                .padding(.horizontal, UI.pagePadding)
                .padding(.top, 16)
                .padding(.bottom, 14)

            CardRule()
                .padding(.horizontal, UI.pagePadding)

            if !hasNet {
                notCreatedActions
            } else if let group {
                createdActions(group)
            }

            if let errorText {
                WifiErrorNote(text: errorText) { self.errorText = nil }
                    .padding(.horizontal, UI.pagePadding)
                    .padding(.top, 14)
            }
        }
    }

    /// 未创建：只有一颗「添加」，不上任何解释文字。
    @ViewBuilder
    private var notCreatedActions: some View {
        let singleBandMlo = kind == .mlo && createBands.count < 2
        WifiWideButton(text: singleBandMlo ? "只有一个频段，无法聚合" : addTitle,
                       tint: WifiPalette.accent,
                       enabled: !singleBandMlo) {
            creating = true
        }
        .padding(.horizontal, UI.pagePadding)
        .padding(.top, 16)
    }

    /// 已创建：设置行（点整行进编辑）→ IoT 的随机 BSSID → 行尾一颗红字删除。
    @ViewBuilder
    private func createdActions(_ group: WifiNetGroup) -> some View {
        VStack(spacing: 0) {
            Button {
                if group.editable { editingGroup = group }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: 20)
                    Text("网络设置")
                        .font(.system(size: 15))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, UI.pagePadding)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!group.editable || busy)

            if kind == .iot {
                CardRule().padding(.horizontal, UI.pagePadding)
                WifiLineRow(label: "随机 BSSID", value: group.randomBSSID ? "已开启" : "未开启")
            }

            CardRule().padding(.horizontal, UI.pagePadding)

            HStack {
                Spacer(minLength: 0)
                Button {
                    onConfirmDelete(group)
                } label: {
                    Text("删除网络")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(danger)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!group.editable || busy)
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, 6)
        }
    }

    // MARK: 计算

    /// 创建页要勾的频段（原始代号 `2.4` / `5` / `6`）。有模板成员就按成员的，
    /// 没建过就退回路由器报告的频段。
    private var createBands: [String] {
        let list = (group?.members.isEmpty == false ? group!.members : info.bands)
        var unique: [String] = []
        for band in list where !band.band.isEmpty && !unique.contains(band.band) {
            unique.append(band.band)
        }
        return unique
    }

    /// 这一组支持的频段（`2.4G / 5G`），没成员就退回全部频段的短名。
    private var supportedBands: String {
        let list = (group?.members.isEmpty == false ? group!.members : info.bands)
        var unique: [String] = []
        for band in list {
            let name = wifiShortBand(band.band)
            if !name.isEmpty && !unique.contains(name) { unique.append(name) }
        }
        return unique.isEmpty ? "2.4G / 5G" : unique.joined(separator: " / ")
    }

    /// IoT 组里在线的那几台。
    ///
    /// 归属有两条线，任一对上就算：`dev`（`ra3` 这种 VAP 名，旧固件才有）
    /// 与 `netTag`（`gl-clients` 的 `iface` 后缀 `_Iot`，这台固件只有这条）。
    private var iotClients: [NetClient] {
        guard let group else { return [] }
        let ifnames = Set(group.members.map(\.ifname).filter { !$0.isEmpty })
        return info.onlineClients.filter { client in
            guard !client.wired else { return false }
            if !client.dev.isEmpty, ifnames.contains(client.dev) { return true }
            return client.netTag == "iot"
        }
    }

    /// IoT 在线台数：优先数这一组各网口的关联终端（`iw station dump`，和路由器后台同源），
    /// 读不到关联表时才退回上面那份名单。
    private var iotOnlineCount: Int {
        guard let group else { return 0 }
        let exact = group.members.reduce(0) { $0 + $1.clients }
        return exact > 0 ? exact : iotClients.count
    }

    /// IoT 共用信道：优先这一组的 2.4G，其次主网 2.4G，再其次组内任一段。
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

    /// 真正在广播的频段串（`ssidOn` 且 radio 没关）。
    ///
    /// `WifiNetGroup.onBandShort` 只看 `ssidOn`：radio 被关掉的频段它也算进来。
    /// 读数与胶囊用这个，否则界面说「2.4G · 5G 开着」，实际只有 2.4G 有信号。
    private var liveBandShort: String {
        guard let group else { return "" }
        var names: [String] = []
        for member in group.members where member.ssidOn && !member.radioOff {
            let name = wifiShortBand(member.band)
            if !name.isEmpty && !names.contains(name) { names.append(name) }
        }
        return names.joined(separator: " · ")
    }

    /// 未创建时那三格读数。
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
                    WifiMetric(label: "可聚合频段", value: "2.4G + 5G"),
                    WifiMetric(label: "推荐安全性", value: "WPA3")]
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
            // 具体是谁挂在下面：色带底纹只画波纹，设备名放读数副行，信息不丢也不多占一行。
            return [WifiMetric(label: "在线设备",
                               value: "\(iotOnlineCount) 台",
                               sub: iotClients.first?.displayName),
                    WifiMetric(label: "共用信道", value: iotSharedChannel),
                    WifiMetric(label: "随机 BSSID", value: group.randomBSSID ? "已开启" : "未开启")]
        default:
            return [WifiMetric(label: "在线终端", value: "\(group.clients) 台"),
                    WifiMetric(label: "聚合链路", value: liveBandShort.isEmpty ? "2.4G · 5G" : liveBandShort),
                    WifiMetric(label: "安全标准", value: group.securityLabel.isEmpty ? "—" : group.securityLabel)]
        }
    }

    private var addTitle: String {
        switch kind {
        case .guest: return "添加访客网络"
        case .iot: return "添加 IoT 网络"
        default: return "添加多链路 (MLO)"
        }
    }

    // MARK: 写

    private func copyKey(_ key: String, label: String) {
        UIPasteboard.general.string = key
        model.notice = Notice(kind: .ok, title: "密码已复制", detail: label)
    }

    private func setGroup(_ on: Bool) {
        guard let group, !busy else { return }
        busy = true
        errorText = nil
        Task {
            // 整组开 / 关交给 `setWifiGroup`：成员、`mld0`、`network.guest|iot`
            // 与桥接接口它一起处理，还会把 `init` 摆对。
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

// MARK: - 色带底纹

/// 访客：终端 → 隔离 → 互联网 三点一线，压在色带右侧当底纹。
private struct GuestHeroGlyph: View {
    let tint: Color
    let active: Bool

    var body: some View {
        HStack(spacing: 0) {
            symbol("iphone", size: 19)
            link
            symbol("shield.lefthalf.filled", size: 21)
            link
            symbol("globe", size: 19)
        }
        .frame(width: 136, height: 70)
    }

    private func symbol(_ name: String, size: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .regular))
            .foregroundStyle(tint.opacity(active ? 0.9 : 0.5))
            .frame(maxWidth: .infinity)
    }

    private var link: some View {
        Capsule()
            .fill(tint.opacity(active ? 0.55 : 0.3))
            .frame(width: 12, height: 1.5)
    }
}

/// IoT：三层同心波纹，压在色带右侧。
private struct IotHeroGlyph: View {
    let tint: Color
    let active: Bool

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(tint.opacity(active ? 0.32 : 0.18),
                              style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                .frame(width: 96, height: 96)
            Circle()
                .strokeBorder(tint.opacity(active ? 0.44 : 0.26), lineWidth: 1.2)
                .frame(width: 64, height: 64)
            Circle()
                .fill(tint.opacity(active ? 0.22 : 0.12))
                .frame(width: 32, height: 32)
            Circle()
                .strokeBorder(tint.opacity(active ? 0.7 : 0.4), lineWidth: 1.4)
                .frame(width: 32, height: 32)
        }
        .frame(width: 120, height: 100)
    }
}

/// 多链路：两条频段胶囊汇入一个 MLO 环。
private struct MloHeroGlyph: View {
    let tint: Color
    let active: Bool

    var body: some View {
        HStack(spacing: 7) {
            VStack(alignment: .trailing, spacing: 7) {
                pill(width: 44)
                pill(width: 32)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(tint.opacity(active ? 0.65 : 0.35), lineWidth: 1.2)
                Text("MLO")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(tint.opacity(active ? 0.9 : 0.5))
            }
            .frame(width: 46, height: 46)
            Image(systemName: "wifi")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint.opacity(active ? 0.85 : 0.45))
                .padding(.leading, 2)
        }
        .frame(width: 128, height: 70)
    }

    private func pill(width: CGFloat) -> some View {
        Capsule()
            .fill(tint.opacity(active ? 0.42 : 0.22))
            .frame(width: width, height: 6)
    }
}
