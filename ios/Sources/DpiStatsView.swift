import SwiftUI
import UIKit

/// 应用详情二级页的路由值（v4.4.4：子页走值路由，不再用 @State 驱动 navigationDestination(item:)）。
private struct DpiAppRoute: Hashable {
    let app: DpiAppTraffic
}

/// DPI 引擎数据统计总览页（v3.9.0，v3.9.1 优化切页与刷新稳定性）。
///
/// 全部数据通过路由器官方 `ubus call gl-session call`（`dpi` + `flow_statistics`）按需拉取，
/// 不进入 2 秒高频轮询。支持开启/关闭统计、切换 1 小时 / 1 天 / 7 天窗口、
/// 查看总流量分时柱状图、应用排行、终端设备排行、搜索过滤及清空统计记录。
struct DpiStatsView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    private enum RankTab: String, CaseIterable, Identifiable {
        case apps
        case clients

        var id: String { rawValue }
        var title: String { self == .apps ? "应用排行" : "设备排行" }
    }

    @State private var rankTab: RankTab = .apps
    @State private var searchText = ""
    @State private var confirmClear = false
    @State private var pendingEnabled: Bool? = nil

    private var state: DpiOverviewState { model.dpiState }

    /// 仅当 DPI 基础引擎已就绪且统计规则开启时，数据统计才处于有效开启状态。
    private var effectiveEnabled: Bool {
        state.engine.ready && state.enabled
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                controlCard

                if let err = state.error, !err.isEmpty {
                    ErrorBanner(text: err) {
                        model.dpiState.error = nil
                    }
                }

                if !state.loaded {
                    loadingSkeleton
                } else if !effectiveEnabled {
                    disabledStateCard
                } else {
                    overviewCard
                    rankingCard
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
        .navigationTitle("数据统计")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationDestination(for: DpiAppRoute.self) { route in
            DpiAppDetailView(app: route.app, window: model.dpiState.window)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard model.connected, !model.dpiBusy, !model.dpiLoading else { return }
                    Task { await model.refreshDpiOverview(window: model.dpiState.window) }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .navBarTint()
                .accessibilityLabel("刷新数据统计")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard model.connected, effectiveEnabled, !model.dpiBusy, state.totalBytes > 0 else { return }
                    confirmClear = true
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(!model.connected || !effectiveEnabled || state.totalBytes <= 0)
                .navBarTint()
                .accessibilityLabel("清空统计数据")
            }
        }
        .onAppear {
            model.pushSecondarySuspend()
        }
        .onDisappear {
            model.popSecondarySuspend()
        }
        .overlay {
            if confirmClear {
                SheetOverlay(onDismiss: { confirmClear = false }) {
                    SheetOverlayCard {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("清除统计数据？")
                                .font(.system(size: 17, weight: .semibold))
                            Text("将清空路由器本地数据库中的所有 DPI 流量统计历史，后续会重新开始累计。")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 10) {
                            SheetOverlayButton(title: "取消") { confirmClear = false }
                            SheetOverlayButton(title: "立即清除", tint: .red) {
                                confirmClear = false
                                Task { await model.clearDpiStatistics() }
                            }
                        }
                    }
                }
            }
        }
        .task {
            if !model.dpiState.loaded {
                // 让出 push 动画首帧，避免切入数据统计页卡顿。
                try? await Task.sleep(for: .milliseconds(260))
                if Task.isCancelled || model.dpiState.loaded { return }
                await model.refreshDpiOverview()
            }
        }
    }

    // MARK: - 控制与引擎卡片

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.blue)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text("DPI 数据统计")
                            .font(UI.cardTitle())
                            .foregroundStyle(Color.primary)
                        if state.loaded {
                            if state.engine.ready {
                                StatusTag(text: "核心就绪", color: .green)
                            } else {
                                StatusTag(text: "引擎未开启", color: .orange)
                            }
                        }
                    }
                    Text(engineSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if model.dpiBusy {
                    ProgressView()
                        .controlSize(.small)
                }

                Toggle("", isOn: Binding(
                    get: { pendingEnabled ?? effectiveEnabled },
                    set: { newValue in
                        guard newValue != (pendingEnabled ?? effectiveEnabled) else { return }
                        pendingEnabled = newValue
                        Task {
                            await model.setDpiFlowEnabled(newValue)
                            pendingEnabled = nil
                        }
                    }
                ))
                .labelsHidden()
                .blueSwitch()
                .disabled(!model.connected || model.dpiBusy || !state.loaded)
            }

            if state.loaded && effectiveEnabled {
                CardRule()
                windowSelector
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private var engineSubtitle: String {
        if !model.connected { return "需先连接路由器" }
        let prog = state.engine.programVersion
        let lib = state.engine.libVersion
        if !prog.isEmpty && !lib.isEmpty {
            return "程序 v\(prog) · 库 v\(lib)"
        }
        if !lib.isEmpty {
            return "特征库 v\(lib)"
        }
        if !prog.isEmpty {
            return "程序 v\(prog)"
        }
        return "路由器本地深度包检测统计"
    }

    private var windowSelector: some View {
        let trackFill = Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05)
        let activeFill = Color.blue.opacity(colorScheme == .dark ? 0.24 : 0.14)
        return HStack(spacing: 4) {
            ForEach(DpiTimeWindow.allCases) { item in
                let isSelected = (state.window == item)
                Button {
                    guard !model.dpiBusy, state.window != item else { return }
                    Task { await model.refreshDpiOverview(window: item) }
                } label: {
                    Text(item.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background {
                            if isSelected {
                                Capsule().fill(activeFill)
                            }
                        }
                        .overlay {
                            if isSelected {
                                Capsule().strokeBorder(Color.blue.opacity(0.28), lineWidth: 0.6)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(trackFill, in: Capsule())
    }

    // MARK: - 加载骨架 & 未启用空状态

    private var loadingSkeleton: some View {
        VStack(spacing: UI.cardSpacing) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SkeletonBar(width: 96, height: 15)
                    Spacer()
                    SkeletonBar(width: 64, height: 12)
                }
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 6) {
                        SkeletonBar(width: 112, height: 22, radius: 7)
                        SkeletonBar(width: 128, height: 11)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        SkeletonBar(width: 72, height: 12)
                        SkeletonBar(width: 72, height: 12)
                    }
                }
                CardRule()
                SkeletonBar(width: 260, height: 108, radius: 10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SkeletonBar(width: 96, height: 15)
                    Spacer()
                    SkeletonBar(width: 58, height: 12)
                }
                ForEach(0..<5, id: \.self) { idx in
                    if idx > 0 { CardRule(leading: 44) }
                    HStack(spacing: 10) {
                        SkeletonBar(width: 32, height: 32, radius: 9)
                        VStack(alignment: .leading, spacing: 5) {
                            SkeletonBar(width: 96, height: 13)
                            SkeletonBar(width: 136, height: 10)
                        }
                        Spacer()
                        SkeletonBar(width: 62, height: 13)
                    }
                    .padding(.vertical, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
        }
    }

    private var disabledStateCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.12))
                Image(systemName: "chart.pie.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.blue)
            }
            .frame(width: 52, height: 52)

            VStack(spacing: 6) {
                Text(!state.engine.ready ? "DPI 引擎未开启" : "数据统计未开启")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Text(!state.engine.ready
                     ? "需先开启路由器 DPI 基础引擎，才能统计各应用与设备流量（开启时固件将自动关闭硬件网络加速）。"
                     : "开启后将在路由器本地按 1 小时、1 天或 7 天统计各应用与设备流量（开启时固件将自动关闭硬件网络加速）。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                pendingEnabled = true
                Task {
                    await model.setDpiFlowEnabled(true)
                    pendingEnabled = nil
                }
            } label: {
                HStack(spacing: 6) {
                    if model.dpiBusy {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                    Text(model.dpiBusy
                         ? (!state.engine.ready ? "正在开启 DPI 引擎…" : "正在开启…")
                         : (!state.engine.ready ? "开启 DPI 引擎并启用统计" : "启用数据统计"))
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    Color.blue,
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
                .cardTapShape()
            }
            .buttonStyle(.plain)
            .disabled(!model.connected || model.dpiBusy)
            .padding(.top, 2)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .cardSurface()
    }

    // MARK: - 总流量概览卡

    private var overviewCard: some View {
        CardPanel("总流量概览", icon: "chart.xyaxis.line", trailing: state.window.title) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(formatBytes(state.totalBytes))
                            .font(.system(size: UI.heroSize, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text("\(state.apps.count) 个应用 · \(state.clients.count) 台设备")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 4) {
                        HStack(spacing: 4) {
                            Text("↓")
                                .foregroundStyle(Color.blue)
                            Text(formatBytes(state.totalDownload))
                                .foregroundStyle(Color.primary)
                        }
                        HStack(spacing: 4) {
                            Text("↑")
                                .foregroundStyle(Color.purple)
                            Text(formatBytes(state.totalUpload))
                                .foregroundStyle(Color.primary)
                        }
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                }

                CardRule()

                DpiBarChart(buckets: state.buckets, window: state.window)
            }
        }
    }

    // MARK: - 应用与设备排行卡

    private var filteredApps: [DpiAppTraffic] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return state.apps }
        return state.apps.filter { app in
            app.displayName.lowercased().contains(kw) ||
            app.applicationName.lowercased().contains(kw)
        }
    }

    private var rankingCard: some View {
        let trailing = rankTab == .apps ? "共 \(state.apps.count) 项" : "共 \(state.clients.count) 台"

        return CardPanel("流量排行", icon: "list.bullet.rectangle", trailing: trailing) {
            VStack(alignment: .leading, spacing: 12) {
                rankSegmentedBar

                if rankTab == .apps {
                    appsRankingBody
                } else {
                    clientsRankingBody
                }
            }
        }
    }

    private var rankSegmentedBar: some View {
        let store = BackgroundImageStore.shared
        let dark = colorScheme == .dark
        let trackFill = dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.055)
        let activeFill = dark
            ? Color.white.opacity(0.16)
            : Color.white.opacity(max(0.32, store.surfaceFillAlpha))
        let activeBorder = dark ? Color.white.opacity(0.20) : Color.black.opacity(0.06)
        return HStack(spacing: 4) {
            ForEach(RankTab.allCases) { tab in
                let active = (rankTab == tab)
                let count = tab == .apps ? state.apps.count : state.clients.count
                Button {
                    rankTab = tab
                } label: {
                    Text("\(tab.title) (\(count))")
                        .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                        .monospacedDigit()
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background {
                            if active {
                                Capsule()
                                    .fill(activeFill)
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(activeBorder, lineWidth: 0.6)
                                    }
                                    .shadow(color: (!dark && !store.isOn) ? Color.black.opacity(0.06) : .clear, radius: 2, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(trackFill, in: Capsule())
    }

    @ViewBuilder
    private var appsRankingBody: some View {
        if state.apps.isEmpty {
            Text("当前时间段内暂无应用流量统计记录")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 18)
        } else {
            topShareBar

            if state.apps.count > 6 {
                searchField
            }

            let list = filteredApps
            if list.isEmpty {
                Text("未找到匹配「\(searchText)」的应用或协议")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                let denominator = max(state.totalBytes, state.apps.first?.total ?? 1, 1)
                LazyVStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, app in
                        if index > 0 { CardRule(leading: 44) }
                        NavigationLink(value: DpiAppRoute(app: app)) {
                            appRow(app, shareTotal: denominator)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var topShareBar: some View {
        let palette: [Color] = [.blue, .indigo, .teal, .purple, .orange]
        let restColor = Color.primary.opacity(colorScheme == .dark ? 0.24 : 0.16)
        let total = max(state.totalBytes, state.apps.reduce(0) { $0 + $1.total }, 1)
        let topFive = Array(state.apps.prefix(5))
        let topSum = topFive.reduce(0) { $0 + $1.total }
        let rest = max(0, total - topSum)
        let hasRest = rest > 0 && state.apps.count > 5

        return VStack(alignment: .leading, spacing: 8) {
            Canvas { context, size in
                let width = max(1, size.width)
                let height = size.height
                let gap: CGFloat = 2
                let segCount = topFive.count + (hasRest ? 1 : 0)
                guard segCount > 0 else { return }
                let usableWidth = max(1, width - gap * CGFloat(max(0, segCount - 1)))
                var cursor: CGFloat = 0

                for (idx, item) in topFive.enumerated() {
                    let w = max(4, usableWidth * CGFloat(item.total / total))
                    let drawW = min(w, max(0, width - cursor))
                    if drawW > 0 {
                        let rect = CGRect(x: cursor, y: 0, width: drawW, height: height)
                        context.fill(
                            Path(roundedRect: rect, cornerRadius: 2),
                            with: .color(palette[idx % palette.count])
                        )
                    }
                    cursor += w + gap
                }

                if hasRest, cursor < width {
                    let rect = CGRect(x: cursor, y: 0, width: max(2, width - cursor), height: height)
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: 2),
                        with: .color(restColor)
                    )
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())

            // 紧凑两列图例
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], alignment: .leading, spacing: 4) {
                ForEach(Array(topFive.enumerated()), id: \.element.id) { idx, item in
                    let pct = (item.total / total) * 100
                    HStack(spacing: 5) {
                        Circle()
                            .fill(palette[idx % palette.count])
                            .frame(width: 6, height: 6)
                        Text(item.displayName)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(String(format: "%.1f%%", pct))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                if rest > 0 && state.apps.count > 5 {
                    let pct = (rest / total) * 100
                    HStack(spacing: 5) {
                        Circle()
                            .fill(restColor)
                            .frame(width: 6, height: 6)
                        Text("其余应用")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(String(format: "%.1f%%", pct))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var searchField: some View {
        let fill = Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05)
        return HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            TextField("搜索应用或协议", text: $searchText)
                .font(.system(size: 13))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func appRow(_ app: DpiAppTraffic, shareTotal: Double) -> some View {
        let fraction = max(0, min(1, app.total / shareTotal))
        let pctText = fraction * 100 >= 0.1
            ? String(format: "%.1f%%", fraction * 100)
            : "<0.1%"

        return HStack(spacing: 10) {
            DpiAppIconView(iconURL: app.iconURL, name: app.displayName, appId: app.applicationId, size: 32)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(app.displayName)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    if app.applicationId == "0" {
                        Text("协议")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                }

                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Color.blue)
                            .scaleEffect(x: max(0.015, CGFloat(fraction)), y: 1, anchor: .leading)
                    }
                    .clipShape(Capsule())
                    .frame(height: 3.5)

                Text("↓ \(formatBytes(app.download))  ↑ \(formatBytes(app.upload))")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(formatBytes(app.total))
                    .font(.system(size: 13.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.primary)
                Text(pctText)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var clientsRankingBody: some View {
        if state.clients.isEmpty {
            Text("当前时间段内暂无设备流量记录")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 18)
        } else {
            let denominator = max(state.totalBytes, state.clients.first?.total ?? 1, 1)
            let clientMap = Dictionary(
                model.network.clients.map { ($0.mac.uppercased(), $0) },
                uniquingKeysWith: { first, _ in first }
            )
            LazyVStack(spacing: 0) {
                ForEach(Array(state.clients.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { CardRule(leading: 44) }
                    clientRow(item, shareTotal: denominator, netClient: clientMap[item.mac.uppercased()])
                }
            }
        }
    }

    private func clientRow(_ item: DpiClientTraffic, shareTotal: Double, netClient: NetClient?) -> some View {
        let title: String = {
            if let netClient, !netClient.displayName.isEmpty {
                return netClient.displayName
            }
            if !item.hostname.isEmpty {
                return item.hostname
            }
            return item.mac
        }()
        let tint: Color = {
            if let netClient {
                return netClient.wired ? NetPalette.wired : NetPalette.wifi
            }
            return .blue
        }()
        let fraction = max(0, min(1, item.total / shareTotal))
        let pctText = fraction * 100 >= 0.1
            ? String(format: "%.1f%%", fraction * 100)
            : "<0.1%"
        let activeSuffix = item.localizedLastActive.isEmpty ? "" : " · \(item.localizedLastActive)"

        return HStack(spacing: 10) {
            if let netClient {
                ClientBadgeIcon(client: netClient, tint: tint, size: 32)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.blue)
                }
                .frame(width: 32, height: 32)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    if let netClient, !netClient.ip.isEmpty {
                        Text(netClient.ip)
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(tint)
                            .scaleEffect(x: max(0.015, CGFloat(fraction)), y: 1, anchor: .leading)
                    }
                    .clipShape(Capsule())
                    .frame(height: 3.5)

                Text("↓ \(formatBytes(item.download))  ↑ \(formatBytes(item.upload))\(activeSuffix)")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(formatBytes(item.total))
                    .font(.system(size: 13.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.primary)
                Text(pctText)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 9)
    }
}

// MARK: - 单个应用流量详情页

struct DpiAppDetailView: View {
    @Environment(AppModel.self) private var model: AppModel
    let app: DpiAppTraffic
    let window: DpiTimeWindow

    @State private var loading = false
    @State private var detail: DpiAppDetail?
    @State private var loadError: String?

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                if let loadError, !loadError.isEmpty {
                    ErrorBanner(text: loadError) { self.loadError = nil }
                }

                summaryCard
                trendCard
                clientsCard
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle(app.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard !loading else { return }
                    Task { await loadDetail() }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .navBarTint()
                .accessibilityLabel("刷新应用详情")
            }
        }
        .onAppear {
            model.pushSecondarySuspend()
        }
        .onDisappear {
            model.popSecondarySuspend()
        }
        .task {
            // 等待 push 转场动画完成首帧再发起加载，避免切页瞬间掉帧。
            try? await Task.sleep(for: .milliseconds(240))
            if Task.isCancelled { return }
            await loadDetail()
        }
    }

    private func loadDetail() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let res = await model.fetchDpiAppDetail(app: app, window: window)
        if let fetched = res.detail {
            detail = fetched
            loadError = nil
        } else if let err = res.error {
            loadError = err
        }
    }

    private var summaryCard: some View {
        let dl = detail?.totalDownload ?? app.download
        let ul = detail?.totalUpload ?? app.upload
        let tot = dl + ul
        let hostLabel: String = {
            let raw = detail?.url ?? ""
            guard !raw.isEmpty else { return "" }
            return raw.replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                DpiAppIconView(
                    iconURL: detail?.logoURL.isEmpty == false ? (detail?.logoURL ?? app.iconURL) : app.iconURL,
                    name: app.displayName,
                    appId: app.applicationId,
                    size: 42
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(detail?.label.isEmpty == false ? (detail?.label ?? app.displayName) : app.displayName)
                            .font(UI.title())
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        if detail?.blocked == true {
                            StatusTag(text: "已拦截", color: .orange)
                        }
                    }

                    if !hostLabel.isEmpty {
                        Text(hostLabel)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("\(window.title) · \(app.packets) 个数据包")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 6)
            }

            if let desc = detail?.desc, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            CardRule()

            HStack(spacing: 10) {
                detailStatCell(title: "总流量", value: formatBytes(tot), color: .primary)
                CardVerticalRule().frame(height: 28)
                detailStatCell(title: "下载", value: formatBytes(dl), color: .blue)
                CardVerticalRule().frame(height: 28)
                detailStatCell(title: "上传", value: formatBytes(ul), color: .purple)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func detailStatCell(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trendCard: some View {
        CardPanel("分时趋势", icon: "chart.bar.fill", trailing: window.title) {
            if detail == nil && loading {
                SkeletonBar(width: 240, height: 110, radius: 10)
            } else {
                DpiBarChart(buckets: detail?.buckets ?? [], window: window)
            }
        }
    }

    private var clientsCard: some View {
        let list = detail?.clients ?? []
        return CardPanel("使用设备", icon: "laptopcomputer.and.iphone", trailing: "\(list.count) 台") {
            if detail == nil && loading {
                VStack(spacing: 10) {
                    SkeletonBar(width: 220, height: 16)
                    SkeletonBar(width: 190, height: 16)
                }
                .padding(.vertical, 6)
            } else if list.isEmpty {
                Text("暂无该应用的终端使用明细")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { idx, client in
                        if idx > 0 { CardRule(leading: 44) }
                        detailClientRow(client)
                    }
                }
            }
        }
    }

    private func detailClientRow(_ client: DpiClientTraffic) -> some View {
        let netClient = model.network.clients.first { $0.mac.uppercased() == client.mac.uppercased() }
        let name: String = {
            if let netClient, !netClient.displayName.isEmpty {
                return netClient.displayName
            }
            return client.hostname.isEmpty ? client.mac : client.hostname
        }()
        let tint: Color = {
            if let netClient {
                return netClient.wired ? NetPalette.wired : NetPalette.wifi
            }
            return .blue
        }()
        let activeText = client.localizedLastActive

        return HStack(spacing: 10) {
            if let netClient {
                ClientBadgeIcon(client: netClient, tint: tint, size: 32)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.blue)
                }
                .frame(width: 32, height: 32)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Text("↓ \(formatBytes(client.download))  ↑ \(formatBytes(client.upload))\(activeText.isEmpty ? "" : " · \(activeText)")")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(formatBytes(client.total))
                    .font(.system(size: 13.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.primary)
                Text("\(client.packets) 包")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 9)
    }
}

// MARK: - 堆叠分时柱状图（纯 Canvas）

private struct DpiBarChart: View {
    let buckets: [DpiTimeBucket]
    let window: DpiTimeWindow

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedIndex: Int? = nil
    @State private var canvasWidth: CGFloat = 1

    private var peak: Double {
        max(buckets.map(\.total).max() ?? 0, 1024)
    }

    private var hasNonZeroTraffic: Bool {
        buckets.contains { $0.total > 0 }
    }

    var body: some View {
        let maxVal = peak
        let selected: DpiTimeBucket? = {
            guard let idx = selectedIndex, buckets.indices.contains(idx) else { return nil }
            return buckets[idx]
        }()

        VStack(alignment: .leading, spacing: 6) {
            if let selected {
                HStack(spacing: 8) {
                    Text(formatBucketRange(selected))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.primary)
                    Spacer(minLength: 4)
                    Text("↓ \(formatBytes(selected.download))")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.blue)
                    Text("↑ \(formatBytes(selected.upload))")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.purple)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            if buckets.isEmpty || !hasNonZeroTraffic {
                Text("当前时间段暂无流量分布")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 110)
            } else {
                Canvas { context, size in
                    let count = buckets.count
                    guard count > 0, size.width > 1, size.height > 4 else { return }

                    let gridColor = Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07)
                    let bottomY = size.height - 2
                    let midY = bottomY * 0.5
                    for (idx, y) in [CGFloat(2), midY, bottomY].enumerated() {
                        var line = Path()
                        line.move(to: CGPoint(x: 0, y: y))
                        line.addLine(to: CGPoint(x: size.width, y: y))
                        let style = idx == 2
                            ? StrokeStyle(lineWidth: 0.6)
                            : StrokeStyle(lineWidth: 0.5, dash: [3, 3])
                        context.stroke(line, with: .color(gridColor), style: style)
                    }

                    let slotWidth = size.width / CGFloat(count)
                    let gap = max(2, min(6, slotWidth * 0.25))
                    let barWidth = max(3, slotWidth - gap)
                    let usableHeight = max(1, bottomY - 4)

                    for (idx, bucket) in buckets.enumerated() {
                        let x = CGFloat(idx) * slotWidth + (slotWidth - barWidth) * 0.5
                        let totalH = CGFloat(max(0, min(1, bucket.total / maxVal))) * usableHeight
                        let dlH = CGFloat(max(0, min(1, bucket.download / maxVal))) * usableHeight
                        let ulH = max(0, totalH - dlH)
                        let isDimmed = selectedIndex != nil && selectedIndex != idx
                        let alphaScale: Double = isDimmed ? 0.35 : 1.0

                        if dlH > 0 {
                            let h = max(2, dlH)
                            let rect = CGRect(x: x, y: bottomY - h, width: barWidth, height: h)
                            let radius = min(3, barWidth * 0.45)
                            context.fill(
                                Path(roundedRect: rect, cornerRadius: radius),
                                with: .color(Color.blue.opacity(alphaScale))
                            )
                        }

                        if ulH > 0.5 {
                            let h = max(2, ulH)
                            let dlTop = bottomY - max(2, dlH)
                            let y = max(2, dlTop - h)
                            let rect = CGRect(x: x, y: y, width: barWidth, height: h)
                            let radius = min(3, barWidth * 0.45)
                            context.fill(
                                Path(roundedRect: rect, cornerRadius: radius),
                                with: .color(Color.purple.opacity(0.9 * alphaScale))
                            )
                        }
                    }
                }
                .frame(height: 112)
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { canvasWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, w in canvasWidth = w }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { location in
                    let count = buckets.count
                    guard count > 0, canvasWidth > 1 else { return }
                    let idx = max(0, min(count - 1, Int(location.x / (canvasWidth / CGFloat(count)))))
                    selectedIndex = (selectedIndex == idx) ? nil : idx
                }

                axisLabels
            }
        }
        .onChange(of: buckets) { _, _ in
            selectedIndex = nil
        }
    }

    private var axisLabels: some View {
        let firstLabel = buckets.first.map { formatAxisTime($0.startTime) } ?? ""
        let midLabel = buckets.count >= 3 ? formatAxisTime(buckets[buckets.count / 2].startTime) : ""
        let lastLabel = buckets.last.map { formatAxisTime($0.endTime) } ?? ""

        return HStack {
            Text(firstLabel)
            Spacer()
            if !midLabel.isEmpty {
                Text(midLabel)
                Spacer()
            }
            Text(lastLabel)
        }
        .font(.system(size: 10))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private static let axisDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "M/d"
        return fmt
    }()

    private static let bucketDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "M月d日"
        return fmt
    }()

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private func formatAxisTime(_ unix: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(unix))
        let fmt = window == .week ? Self.axisDayFormatter : Self.timeFormatter
        return fmt.string(from: date)
    }

    private func formatBucketRange(_ bucket: DpiTimeBucket) -> String {
        let fmt = window == .week ? Self.bucketDayFormatter : Self.timeFormatter
        let s = fmt.string(from: Date(timeIntervalSince1970: TimeInterval(bucket.startTime)))
        if window == .week { return s }
        let e = fmt.string(from: Date(timeIntervalSince1970: TimeInterval(bucket.endTime)))
        return "\(s)–\(e)"
    }
}

// MARK: - 应用图标与内存图片缓存

@MainActor
private final class DpiIconCache {
    static let shared = DpiIconCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 200
    }

    func image(for urlString: String) -> UIImage? {
        guard !urlString.isEmpty else { return nil }
        return cache.object(forKey: urlString as NSString)
    }

    func load(urlString: String) async -> UIImage? {
        if let hit = image(for: urlString) { return hit }
        guard !urlString.isEmpty, let url = URL(string: urlString) else { return nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let img = UIImage(data: data) else { return nil }
            cache.setObject(img, forKey: urlString as NSString)
            return img
        } catch {
            return nil
        }
    }
}

struct DpiAppIconView: View {
    let iconURL: String
    let name: String
    let appId: String
    var size: CGFloat = 32

    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedImage: UIImage?

    private var tintColor: Color {
        if appId == "0" { return .secondary }
        let choices: [Color] = [.blue, .indigo, .teal, .orange, .purple]
        let hash = abs(name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) })
        return choices[hash % choices.count]
    }

    var body: some View {
        let bgColor = colorScheme == .dark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.04)
        let activeImage = loadedImage ?? DpiIconCache.shared.image(for: iconURL)

        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(bgColor)

            if let uiImage = activeImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.12)
            } else {
                fallbackGlyph
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .onChange(of: iconURL) { _, newURL in
            loadedImage = DpiIconCache.shared.image(for: newURL)
        }
        .task(id: iconURL) {
            guard !iconURL.isEmpty else { return }
            if let hit = DpiIconCache.shared.image(for: iconURL) {
                loadedImage = hit
                return
            }
            loadedImage = await DpiIconCache.shared.load(urlString: iconURL)
        }
    }

    @ViewBuilder
    private var fallbackGlyph: some View {
        if appId == "0" {
            Image(systemName: protocolSymbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(tintColor)
        } else {
            let letter = String(name.prefix(1)).uppercased()
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(tintColor.opacity(0.14))
                Text(letter.isEmpty ? "?" : letter)
                    .font(.system(size: size * 0.44, weight: .bold, design: .rounded))
                    .foregroundStyle(tintColor)
            }
        }
    }

    private var protocolSymbol: String {
        let lower = name.lowercased()
        if lower.contains("tls") || lower.contains("https") { return "lock.shield" }
        if lower.contains("http") { return "globe" }
        if lower.contains("dns") { return "network" }
        if lower == "其他流量" || lower == "other" { return "ellipsis.circle" }
        return "arrow.left.arrow.right.circle"
    }
}
