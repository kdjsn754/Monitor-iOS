import SwiftUI
import UIKit

// MARK: - 原生 Clash / Mihomo 控制面板（v3.9.9）

/// 代理控制面板主视图：直连路由器 Clash / Mihomo External Controller REST API，
/// 原生实现策略组选节点、整组/单节点测速、模式切换、活跃连接管理与分流规则查询，
/// 彻底摆脱内置浏览器加载慢与白屏问题。
struct ClashPanelView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    private enum PanelTab: String, CaseIterable, Identifiable {
        case proxies
        case connections
        case rules

        var id: String { rawValue }
        var title: String {
            switch self {
            case .proxies: return "代理"
            case .connections: return "连接"
            case .rules: return "规则"
            }
        }
    }

    private enum ConnSort: String, CaseIterable, Identifiable {
        case traffic
        case recent

        var id: String { rawValue }
        var title: String { self == .traffic ? "按流量" : "按最新" }
    }

    @Namespace private var tabNS

    @AppStorage("clashGroupTwoColumns") private var twoColumns = true

    @State private var activeTab: PanelTab = .proxies
    @State private var loading = false
    @State private var loaded = false
    @State private var errorText: String?

    @State private var groups: [ClashProxyGroup] = []
    @State private var nodesByName: [String: ClashProxyNode] = [:]
    @State private var expandedGroups: Set<String> = []
    @State private var activeGroupSheet: ClashProxyGroupSheetTarget?
    @State private var nodeSheetSearch = ""
    @State private var nodeSortByDelay = false
    @State private var hideTimeoutNodes = false
    @State private var testingGroups: Set<String> = []
    @State private var testingNodes: Set<String> = []
    @State private var delayTestSession: DelayTestSession?
    @State private var delayTestTask: Task<Void, Never>?

    @State private var connections: [ClashConnectionItem] = []
    @State private var connDownloadTotal: Double = 0
    @State private var connUploadTotal: Double = 0
    @State private var connSearch = ""
    @State private var connSort: ConnSort = .traffic
    @State private var connPaused = false
    @State private var confirmCloseAll = false

    @State private var rules: [ClashRuleItem] = []
    @State private var rulesLoaded = false
    @State private var ruleSearch = ""
    @State private var ruleDisplayLimit = 200

    private var apiClient: ClashAPIClient? {
        guard let host = model.currentProfile?.host, !host.isEmpty else { return nil }
        let port = model.openClash.panelPort > 0 ? model.openClash.panelPort : 9090
        return ClashAPIClient(host: host, port: port, secret: model.openClash.secret)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                tabBar

                if let err = errorText, !err.isEmpty {
                    ErrorBanner(text: err) {
                        errorText = nil
                    }
                }

                switch activeTab {
                case .proxies:
                    proxiesContent
                case .connections:
                    connectionsContent
                case .rules:
                    rulesContent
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
        .navigationTitle("控制面板")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if activeTab == .proxies {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            twoColumns.toggle()
                        }
                    } label: {
                        Image(systemName: twoColumns ? "rectangle.grid.1x2" : "square.grid.2x2")
                    }
                    .navBarTint()
                    .accessibilityLabel(twoColumns ? "切换为单列布局" : "切换为双列布局")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard !loading else { return }
                    Task { await reloadCurrentTab() }
                } label: {
                    ZStack {
                        if loading {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .frame(width: 24, height: 24)
                }
                .navBarTint()
                .disabled(loading)
                .accessibilityLabel("刷新控制面板")
            }
        }
        .sheet(item: $activeGroupSheet) { target in
            if let group = groups.first(where: { $0.name == target.name }) {
                groupNodePickerSheet(group)
                    // 保留系统默认 Liquid Glass（不覆写 presentationBackground），
                    // 展开档控制在 0.85 避免触发 iOS 26 全屏 sheet 自动降级为不透明底。
                    .presentationDetents([.medium, .fraction(0.85)])
                    .presentationDragIndicator(.visible)
            }
        }
        .onChange(of: activeGroupSheet) { _, newValue in
            if newValue != nil {
                nodeSheetSearch = ""
            }
        }
        .onAppear {
            model.pushSecondarySuspend()
        }
        .onDisappear {
            delayTestTask?.cancel()
            delayTestTask = nil
            model.popSecondarySuspend()
        }
        .overlay {
            if let session = delayTestSession {
                delayTestOverlay(session)
            } else if confirmCloseAll {
                SheetOverlay(onDismiss: { confirmCloseAll = false }) {
                    SheetOverlayCard {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("断开全部活跃连接？")
                                .font(.system(size: 17, weight: .semibold))
                            Text("将立即中断路由器当前所有代理与直连会话，正在进行的下载或通话会重新建立连接。")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 10) {
                            SheetOverlayButton(title: "取消") { confirmCloseAll = false }
                            SheetOverlayButton(title: "全部断开", tint: .red) {
                                confirmCloseAll = false
                                Task { await closeAllConnections() }
                            }
                        }
                    }
                }
            }
        }
        .task(id: activeTab) {
            switch activeTab {
            case .proxies:
                if !loaded {
                    try? await Task.sleep(for: .milliseconds(100))
                    if Task.isCancelled { return }
                    await loadProxiesOverview()
                }
            case .connections:
                await loadConnections(silent: false)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    if Task.isCancelled || activeTab != .connections { break }
                    if !connPaused {
                        await loadConnections(silent: true)
                    }
                }
            case .rules:
                if !rulesLoaded {
                    await loadRules()
                }
            }
        }
    }

    // MARK: - 顶部三段浮游胶囊

    private var tabBar: some View {
        let trackFill = Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)
        let activeFill = colorScheme == .dark ? Color.white.opacity(0.16) : Color.white.opacity(0.88)
        let activeBorder = Color.white.opacity(colorScheme == .dark ? 0.14 : 0.72)

        return HStack(spacing: 4) {
            ForEach(PanelTab.allCases) { tab in
                let isSelected = (activeTab == tab)
                let badgeCount: String = {
                    switch tab {
                    case .proxies: return groups.isEmpty ? "" : "\(groups.count)"
                    case .connections: return connections.isEmpty ? "" : "\(connections.count)"
                    case .rules: return rules.isEmpty ? "" : "\(rules.count)"
                    }
                }()
                Button {
                    guard activeTab != tab else { return }
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        activeTab = tab
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(tab.title)
                            .font(.system(size: 13.5, weight: .medium))
                        if !badgeCount.isEmpty {
                            Text(badgeCount)
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(activeFill)
                                .overlay {
                                    Capsule().strokeBorder(activeBorder, lineWidth: 0.6)
                                }
                                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.06),
                                        radius: 6, y: 2)
                                .matchedGeometryEffect(id: "clashTab", in: tabNS)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background { Capsule().fill(trackFill) }
    }

    // MARK: - Tab 1：代理策略组与节点

    @ViewBuilder
    private var proxiesContent: some View {
        if !loaded && loading {
            loadingCard("正在连接控制面板…")
        } else if groups.isEmpty {
            emptyCard(icon: "square.stack.3d.up.slash",
                      title: "未读取到策略组",
                      subtitle: "请确认 OpenClash 正在运行且控制面板端口可达，然后点击右上角刷新。")
        } else if twoColumns {
            let cols = [
                GridItem(.flexible(), spacing: 10),
                GridItem(.flexible(), spacing: 10)
            ]
            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(groups) { group in
                    proxyGroupGridTile(group)
                }
            }
        } else {
            LazyVStack(spacing: UI.cardSpacing) {
                ForEach(groups) { group in
                    proxyGroupCard(group)
                }
            }
        }
    }

    private func proxyGroupGridTile(_ group: ClashProxyGroup) -> some View {
        let isTesting = testingGroups.contains(group.name)
        let delay = resolvedDelay(for: group.now)
        let alive = aliveCount(for: group)
        let pillFill = delay != nil && (delay ?? 0) > 0
            ? delayColor(delay ?? 0).opacity(colorScheme == .dark ? 0.18 : 0.11)
            : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)

        return VStack(alignment: .leading, spacing: 7) {
            Text(group.name)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)

            Text("\(group.type.uppercased()) · \(alive)/\(group.all.count)")
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Color.secondary)
                .lineLimit(1)

            HStack(spacing: 5) {
                Image(systemName: "arrow.right.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)

                Text(group.now.isEmpty ? "未选择" : group.now)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 2)

                Button {
                    guard !isTesting else { return }
                    startGroupDelayTest(group)
                } label: {
                    Group {
                        if isTesting {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.blue)
                        } else if let delay, delay > 0 {
                            Text("\(delay)")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(delayColor(delay))
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .frame(minWidth: 34, minHeight: 22)
                    .padding(.horizontal, 6)
                    .background { Capsule().fill(pillFill) }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("测速 \(group.name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(horizontal: 13, top: 12, bottom: 12)
        .contentShape(RoundedRectangle(cornerRadius: UI.cardRadius, style: .continuous))
        .onTapGesture {
            activeGroupSheet = ClashProxyGroupSheetTarget(name: group.name)
        }
    }

    private func filteredSheetNodes(for group: ClashProxyGroup) -> [String] {
        let kw = nodeSheetSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = group.all.filter { name in
            if !kw.isEmpty && !name.lowercased().contains(kw) {
                return false
            }
            if hideTimeoutNodes, name != group.now {
                if let d = resolvedDelay(for: name), d <= 0 {
                    return false
                }
            }
            return true
        }
        if nodeSortByDelay {
            list.sort { a, b in
                let da = resolvedDelay(for: a)
                let db = resolvedDelay(for: b)
                let rankA: Int = {
                    guard let d = da else { return 1_000_000 }
                    return d > 0 ? d : 2_000_000
                }()
                let rankB: Int = {
                    guard let d = db else { return 1_000_000 }
                    return d > 0 ? d : 2_000_000
                }()
                if rankA != rankB { return rankA < rankB }
                return a.localizedStandardCompare(b) == .orderedAscending
            }
        }
        return list
    }

    private func groupNodePickerSheet(_ group: ClashProxyGroup) -> some View {
        let isTesting = testingGroups.contains(group.name)
        let activeSession = (delayTestSession?.groupName == group.name) ? delayTestSession : nil
        let visibleNodes = filteredSheetNodes(for: group)
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8)
        ]

        return NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    if group.all.count > 6 {
                        searchField(text: $nodeSheetSearch, placeholder: "搜索节点名称")
                    }

                    HStack(spacing: 8) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                nodeSortByDelay.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(nodeSortByDelay ? "按延迟排序" : "默认排序")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(nodeSortByDelay ? Color.blue : Color.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background {
                                Capsule().fill(
                                    (nodeSortByDelay ? Color.blue : Color.primary)
                                        .opacity(colorScheme == .dark ? 0.16 : 0.08)
                                )
                            }
                        }
                        .buttonStyle(.plain)

                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                hideTimeoutNodes.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: hideTimeoutNodes ? "eye.slash.fill" : "eye")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("隐藏超时")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(hideTimeoutNodes ? Color.blue : Color.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background {
                                Capsule().fill(
                                    (hideTimeoutNodes ? Color.blue : Color.primary)
                                        .opacity(colorScheme == .dark ? 0.16 : 0.08)
                                )
                            }
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 4)

                        Text("\(visibleNodes.count)/\(group.all.count)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    if let session = activeSession {
                        let total = max(session.totalCount, 1)
                        let completed = min(session.completedCount, total)
                        HStack(spacing: 8) {
                            ProgressView(value: Double(completed), total: Double(total))
                                .tint(.blue)
                            Text("\(completed)/\(total)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            if !session.finished {
                                Button("取消") {
                                    cancelDelayTest()
                                }
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.red)
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                        }
                    }

                    if visibleNodes.isEmpty {
                        emptyCard(icon: "magnifyingglass",
                                  title: "没有匹配的节点",
                                  subtitle: "尝试清空搜索词或关闭「隐藏超时」。")
                    } else {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(visibleNodes, id: \.self) { nodeName in
                                proxyNodeTile(group: group, nodeName: nodeName)
                            }
                        }
                    }
                }
                .padding(.horizontal, UI.pagePadding)
                .padding(.top, 10)
                .padding(.bottom, UI.pageBottomPadding)
            }
            .scrollIndicators(.hidden)
            .navigationTitle(group.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if isTesting {
                            cancelDelayTest()
                        } else {
                            startGroupDelayTest(group)
                        }
                    } label: {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "bolt.fill")
                        }
                    }
                    .navBarTint()
                    .accessibilityLabel(isTesting ? "取消测速" : "测速 \(group.name)")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        activeGroupSheet = nil
                    }
                    .navBarTint()
                }
            }
        }
    }

    private func proxyGroupCard(_ group: ClashProxyGroup) -> some View {
        let isExpanded = expandedGroups.contains(group.name)
        let isTesting = testingGroups.contains(group.name)
        let selectedDelay = resolvedDelay(for: group.now)
        let visibleNodes = group.all

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if expandedGroups.contains(group.name) {
                            expandedGroups.remove(group.name)
                        } else {
                            expandedGroups.insert(group.name)
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(group.name)
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                Text(group.typeLabel)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background {
                                        Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.06))
                                    }
                            }
                            HStack(spacing: 6) {
                                Text(group.now.isEmpty ? "未选择" : group.now)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.blue)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let delay = selectedDelay {
                                    Text(delayLabel(delay))
                                        .font(.system(size: 11, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(delayColor(delay))
                                }
                                Text("· \(group.all.count) 项")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.secondary)
                                    .monospacedDigit()
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    guard !isTesting else { return }
                    startGroupDelayTest(group)
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.11))
                        if isTesting {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.blue)
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color.blue)
                        }
                    }
                    .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("测速 \(group.name)")

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if expandedGroups.contains(group.name) {
                            expandedGroups.remove(group.name)
                        } else {
                            expandedGroups.insert(group.name)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .frame(width: 24, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if isExpanded {
                CardRule()

                let columns = [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8)
                ]
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(visibleNodes, id: \.self) { nodeName in
                        proxyNodeTile(group: group, nodeName: nodeName)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func proxyNodeTile(group: ClashProxyGroup, nodeName: String) -> some View {
        let isSelected = (group.now == nodeName)
        let node = nodesByName[nodeName]
        let delay = delayValue(for: nodeName)
        let isTesting = testingNodes.contains(nodeName)
        let baseFill = isSelected
            ? Color.blue.opacity(colorScheme == .dark ? 0.22 : 0.12)
            : Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)
        let borderCol = isSelected
            ? Color.blue.opacity(colorScheme == .dark ? 0.65 : 0.45)
            : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07)

        return Button {
            if group.isSelectable {
                Task { await selectNode(group: group.name, node: nodeName) }
            } else {
                Task { await testSingleNodeDelay(nodeName) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 4) {
                    Text(nodeName)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.blue : Color.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 2)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.blue)
                    }
                }

                HStack(spacing: 4) {
                    Text(node?.shortType ?? "节点")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 2)

                    if isTesting {
                        ProgressView()
                            .controlSize(.mini)
                    } else if let delay {
                        Text(delayLabel(delay))
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(delayColor(delay))
                    } else {
                        Text("—")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(.tertiaryLabel))
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(baseFill)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(borderCol, lineWidth: isSelected ? 1 : 0.6)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            if group.isSelectable && !isSelected {
                Button {
                    Task { await selectNode(group: group.name, node: nodeName) }
                } label: {
                    Label("切换到此节点", systemImage: "checkmark.circle")
                }
            }
            Button {
                Task { await testSingleNodeDelay(nodeName) }
            } label: {
                Label("测试此节点延迟", systemImage: "bolt")
            }
        }
    }

    // MARK: - Tab 2：活跃连接

    @ViewBuilder
    private var connectionsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("活跃连接")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("\(connections.count)")
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.primary)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 4) {
                        Text("↓")
                            .foregroundStyle(Color.blue)
                        Text(formatBytes(connDownloadTotal))
                            .foregroundStyle(Color.primary)
                    }
                    HStack(spacing: 4) {
                        Text("↑")
                            .foregroundStyle(Color.purple)
                        Text(formatBytes(connUploadTotal))
                            .foregroundStyle(Color.primary)
                    }
                }
                .font(.system(size: 12.5, weight: .medium))
                .monospacedDigit()
            }

            searchField(text: $connSearch, placeholder: "搜索域名、目标 IP、来源设备或策略")

            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(ConnSort.allCases) { item in
                        let sel = (connSort == item)
                        Button {
                            connSort = item
                        } label: {
                            Text(item.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(sel ? Color.blue : Color.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background {
                                    if sel {
                                        Capsule().fill(Color.blue.opacity(colorScheme == .dark ? 0.22 : 0.13))
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background {
                    Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                }

                Spacer(minLength: 6)

                Button {
                    connPaused.toggle()
                    if !connPaused {
                        Task { await loadConnections(silent: true) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: connPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10.5))
                        Text(connPaused ? "继续" : "暂停")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(connPaused ? Color.orange : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background {
                        Capsule().fill((connPaused ? Color.orange : Color.primary)
                            .opacity(colorScheme == .dark ? 0.16 : 0.08))
                    }
                }
                .buttonStyle(.plain)

                Button {
                    guard !connections.isEmpty else { return }
                    confirmCloseAll = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                        Text("全部断开")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(connections.isEmpty ? Color.secondary : Color.red)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background {
                        Capsule().fill((connections.isEmpty ? Color.primary : Color.red)
                            .opacity(colorScheme == .dark ? 0.16 : 0.10))
                    }
                }
                .buttonStyle(.plain)
                .disabled(connections.isEmpty)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()

        let list = filteredConnections
        if list.isEmpty {
            emptyCard(icon: "link.badge.plus",
                      title: connections.isEmpty ? "当前没有活跃连接" : "无匹配连接",
                      subtitle: connections.isEmpty ? "设备产生网络访问后将在此实时显示。" : "尝试更换搜索关键词。")
        } else {
            LazyVStack(spacing: 10) {
                ForEach(list) { item in
                    connectionRowCard(item)
                }
            }
        }
    }

    private var filteredConnections: [ClashConnectionItem] {
        let kw = connSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base: [ClashConnectionItem] = kw.isEmpty ? connections : connections.filter { item in
            item.displayTarget.lowercased().contains(kw)
                || item.sourceIP.lowercased().contains(kw)
                || item.chainSummary.lowercased().contains(kw)
                || item.ruleSummary.lowercased().contains(kw)
        }
        switch connSort {
        case .traffic:
            return base.sorted { $0.totalBytes > $1.totalBytes }
        case .recent:
            return base.sorted { $0.start > $1.start }
        }
    }

    private func connectionRowCard(_ item: ClashConnectionItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.displayTarget)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Text(item.network.uppercased())
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.blue)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background {
                        Capsule().fill(Color.blue.opacity(colorScheme == .dark ? 0.20 : 0.11))
                    }

                Button {
                    Task { await closeConnection(id: item.id) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 22, height: 22)
                        .background {
                            Circle().fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("断开此连接")
            }

            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.blue)
                Text(item.chainSummary)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.blue)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack(spacing: 8) {
                Text("\(item.sourceIP) · \(item.ruleSummary)")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Text("↓\(formatBytes(item.download))  ↑\(formatBytes(item.upload))")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.secondary)
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    // MARK: - Tab 3：分流规则

    @ViewBuilder
    private var rulesContent: some View {
        let kw = ruleSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched: [ClashRuleItem] = kw.isEmpty ? rules : rules.filter { r in
            r.payload.lowercased().contains(kw)
                || r.proxy.lowercased().contains(kw)
                || r.type.lowercased().contains(kw)
        }
        let visibleCount = kw.isEmpty ? min(matched.count, ruleDisplayLimit) : min(matched.count, 300)
        let visibleRules = Array(matched.prefix(visibleCount))

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                CardTitle(title: "分流规则", icon: "list.bullet.rectangle")
                Spacer(minLength: 6)
                Text(kw.isEmpty ? "共 \(rules.count) 条" : "匹配 \(matched.count) / \(rules.count) 条")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            searchField(text: $ruleSearch, placeholder: "搜索域名、IP 段、规则类型或策略组")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()

        if !rulesLoaded && loading {
            loadingCard("正在读取分流规则…")
        } else if visibleRules.isEmpty {
            emptyCard(icon: "doc.text.magnifyingglass",
                      title: rules.isEmpty ? "未读取到规则" : "没有匹配的规则",
                      subtitle: rules.isEmpty ? "点击右上角刷新重试。" : "尝试更换关键词。")
        } else {
            LazyVStack(spacing: 8) {
                ForEach(visibleRules) { rule in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.payload.isEmpty ? rule.type : rule.payload)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(spacing: 6) {
                                Text(rule.type)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background {
                                        Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                                    }
                                if rule.hitCount > 0 {
                                    Text("命中 \(rule.hitCount)")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.green)
                                }
                            }
                        }

                        Spacer(minLength: 6)

                        Text(rule.proxy)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.blue)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardSurface()
                }

                if kw.isEmpty && matched.count > ruleDisplayLimit {
                    Button {
                        ruleDisplayLimit += 200
                    } label: {
                        Text("加载更多（已显示 \(visibleCount) / \(matched.count)）")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.blue)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.blue.opacity(colorScheme == .dark ? 0.16 : 0.10))
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 通用辅助组件

    private func searchField(text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .font(.system(size: 13.5))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
            if !text.wrappedValue.isEmpty {
                Button {
                    text.wrappedValue = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        }
    }

    private func loadingCard(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func emptyCard(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.primary)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
        .cardSurface()
    }

    private func delayValue(for nodeName: String) -> Int? {
        guard let node = nodesByName[nodeName] else { return nil }
        return node.delay
    }

    /// 穿透策略组链路解析当前最终出口节点的真实延迟（例如 吹雪云 → 自动选择 → 133ms）。
    private func resolvedDelay(for nodeName: String, depth: Int = 0) -> Int? {
        guard !nodeName.isEmpty, depth < 6 else { return nil }
        if let direct = nodesByName[nodeName]?.delay, direct > 0 {
            return direct
        }
        if let subGroup = groups.first(where: { $0.name == nodeName }),
           !subGroup.now.isEmpty, subGroup.now != nodeName {
            return resolvedDelay(for: subGroup.now, depth: depth + 1)
        }
        return nodesByName[nodeName]?.delay
    }

    private func aliveCount(for group: ClashProxyGroup) -> Int {
        group.all.filter { name in
            guard let node = nodesByName[name] else { return false }
            if node.isBuiltin { return node.alive }
            if let d = node.delay { return d > 0 }
            return node.alive
        }.count
    }

    private func delayLabel(_ delay: Int) -> String {
        delay > 0 ? "\(delay) ms" : "超时"
    }

    private func delayColor(_ delay: Int) -> Color {
        if delay <= 0 { return Color.secondary }
        if delay < 150 { return Color.green }
        if delay < 400 { return Color.orange }
        return Color.red
    }

    // MARK: - 数据加载与控制操作

    private func reloadCurrentTab() async {
        switch activeTab {
        case .proxies:
            await loadProxiesOverview()
        case .connections:
            await loadConnections(silent: false)
        case .rules:
            await loadRules()
        }
    }

    private func loadProxiesOverview() async {
        guard let client = apiClient else {
            errorText = "未获取到路由器控制面板地址。"
            return
        }
        loading = true
        defer { loading = false }
        do {
            let overview = try await client.fetchOverview()
            groups = overview.groups
            nodesByName = overview.nodesByName
            loaded = true
            errorText = nil
        } catch {
            errorText = "无法连接控制面板：\(error.localizedDescription)"
        }
    }

    private func selectNode(group: String, node: String) async {
        guard let client = apiClient else { return }
        let oldGroups = groups
        if let idx = groups.firstIndex(where: { $0.name == group }) {
            groups[idx].now = node
        }
        do {
            try await client.selectProxy(group: group, node: node)
            errorText = nil
            let feedback = UISelectionFeedbackGenerator()
            feedback.selectionChanged()
        } catch {
            groups = oldGroups
            errorText = "切换节点失败：\(error.localizedDescription)"
        }
    }

    private func startGroupDelayTest(_ group: ClashProxyGroup) {
        guard let client = apiClient else { return }
        delayTestTask?.cancel()

        let filteredTargets = group.all.filter { name in
            guard let node = nodesByName[name] else { return true }
            return !node.isBuiltin
        }
        let targets = filteredTargets.isEmpty ? group.all : filteredTargets
        delayTestSession = DelayTestSession(
            groupName: group.name,
            totalCount: targets.count,
            completedCount: 0,
            successCount: 0,
            timeoutCount: 0,
            finished: false
        )
        testingGroups.insert(group.name)

        delayTestTask = Task {
            defer {
                testingGroups.remove(group.name)
            }
            let maxConcurrent = 4
            var nextIndex = 0

            await withTaskGroup(of: (String, Int).self) { taskGroup in
                let initialCount = min(maxConcurrent, targets.count)
                for _ in 0..<initialCount {
                    let name = targets[nextIndex]
                    nextIndex += 1
                    taskGroup.addTask {
                        let ms = await client.testNodeDelay(node: name)
                        return (name, ms)
                    }
                }

                for await (name, ms) in taskGroup {
                    if Task.isCancelled { break }
                    if var session = delayTestSession {
                        session.completedCount += 1
                        if ms > 0 {
                            session.successCount += 1
                        } else {
                            session.timeoutCount += 1
                        }
                        delayTestSession = session
                    }
                    if var node = nodesByName[name] {
                        node.delay = ms
                        nodesByName[name] = node
                    }
                    if nextIndex < targets.count && !Task.isCancelled {
                        let nextName = targets[nextIndex]
                        nextIndex += 1
                        taskGroup.addTask {
                            let nextMs = await client.testNodeDelay(node: nextName)
                            return (nextName, nextMs)
                        }
                    }
                }
            }

            guard !Task.isCancelled else { return }
            delayTestSession?.finished = true
            try? await Task.sleep(for: .milliseconds(850))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                delayTestSession = nil
            }
        }
    }

    private func cancelDelayTest() {
        delayTestTask?.cancel()
        delayTestTask = nil
        if let groupName = delayTestSession?.groupName {
            testingGroups.remove(groupName)
        }
        delayTestSession = nil
    }

    // MARK: - 极简自动收起测速进度 HUD

    private func delayTestOverlay(_ session: DelayTestSession) -> some View {
        let total = max(session.totalCount, 1)
        let completed = min(session.completedCount, total)
        let border = LinearGradient(
            colors: [
                Color.white.opacity(colorScheme == .dark ? 0.26 : 0.76),
                Color.white.opacity(colorScheme == .dark ? 0.08 : 0.22)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        return ZStack {
            Color.black.opacity(colorScheme == .dark ? 0.24 : 0.08)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if session.finished {
                        delayTestSession = nil
                    }
                }

            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill((session.finished ? Color.green : Color.blue).opacity(0.16))
                        if session.finished {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Color.green)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.blue)
                        }
                    }
                    .frame(width: 32, height: 32)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.finished ? "测速完成" : "正在测速 · \(session.groupName)")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(session.finished
                             ? "可用 \(session.successCount) · 超时 \(session.timeoutCount)"
                             : "已完成 \(completed) / \(session.totalCount) 个节点")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.secondary)
                            .monospacedDigit()
                    }

                    Spacer(minLength: 0)
                }

                ProgressView(value: Double(completed), total: Double(total))
                    .progressViewStyle(.linear)
                    .tint(session.finished ? Color.green : Color.blue)

                if !session.finished {
                    Button {
                        cancelDelayTest()
                    } label: {
                        Text("取消")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 242)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.ultraThinMaterial)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.9)
            }
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 24, y: 10)
        }
    }

    private func testSingleNodeDelay(_ nodeName: String) async {
        guard let client = apiClient else { return }
        testingNodes.insert(nodeName)
        defer { testingNodes.remove(nodeName) }
        let ms = await client.testNodeDelay(node: nodeName)
        if var node = nodesByName[nodeName] {
            node.delay = ms
            nodesByName[nodeName] = node
        }
    }

    private func loadConnections(silent: Bool) async {
        guard let client = apiClient else { return }
        if !silent { loading = true }
        defer { if !silent { loading = false } }
        do {
            let snap = try await client.fetchConnections()
            connDownloadTotal = snap.downloadTotal
            connUploadTotal = snap.uploadTotal
            connections = snap.items
            if !silent { errorText = nil }
        } catch {
            if !silent {
                errorText = "读取连接列表失败：\(error.localizedDescription)"
            }
        }
    }

    private func closeConnection(id: String) async {
        guard let client = apiClient else { return }
        do {
            try await client.closeConnection(id: id)
            connections.removeAll { $0.id == id }
        } catch {
            errorText = "断开连接失败：\(error.localizedDescription)"
        }
    }

    private func closeAllConnections() async {
        guard let client = apiClient else { return }
        do {
            try await client.closeAllConnections()
            connections = []
            model.notice = Notice(kind: .ok, title: "已断开全部连接", detail: "活跃会话列表已清空。")
        } catch {
            errorText = "断开全部连接失败：\(error.localizedDescription)"
        }
    }

    private func loadRules() async {
        guard let client = apiClient else { return }
        loading = true
        defer { loading = false }
        do {
            rules = try await client.fetchRules()
            rulesLoaded = true
            errorText = nil
        } catch {
            errorText = "读取分流规则失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Clash REST 数据模型

private struct ClashProxyGroupSheetTarget: Identifiable, Equatable {
    var id: String { name }
    let name: String
}

private struct DelayTestSession: Equatable {
    let groupName: String
    var totalCount: Int
    var completedCount: Int
    var successCount: Int
    var timeoutCount: Int
    var finished = false
}

private struct ClashProxyGroup: Identifiable, Equatable {
    var name: String
    var type: String
    var now: String
    var all: [String]
    var hidden: Bool

    var id: String { name }

    var isSelectable: Bool {
        let lower = type.lowercased()
        return lower == "selector" || lower == "smart"
    }

    var typeLabel: String {
        switch type.lowercased() {
        case "selector": return "手动选择"
        case "urltest": return "自动测速"
        case "fallback": return "故障转移"
        case "loadbalance": return "负载均衡"
        case "smart": return "智能选择"
        case "relay": return "链式代理"
        default: return type
        }
    }
}

private struct ClashProxyNode: Equatable {
    var name: String
    var type: String
    var alive: Bool
    var delay: Int?

    var isBuiltin: Bool {
        let lower = type.lowercased()
        return lower == "direct" || lower == "reject" || lower == "rejectdrop"
            || lower == "pass" || lower == "compatible"
    }

    var shortType: String {
        switch type.lowercased() {
        case "direct": return "直连"
        case "reject", "rejectdrop": return "拦截"
        case "selector": return "策略组"
        case "urltest": return "自动"
        case "fallback": return "故障转移"
        case "loadbalance": return "均衡"
        case "shadowsocks": return "SS"
        case "shadowsocksr": return "SSR"
        case "hysteria2": return "Hy2"
        default: return type
        }
    }
}

private struct ClashOverviewSnapshot {
    var isMeta: Bool
    var version: String
    var mode: String
    var groups: [ClashProxyGroup]
    var nodesByName: [String: ClashProxyNode]
}

private struct ClashConnectionItem: Identifiable, Equatable {
    var id: String
    var host: String
    var destinationIP: String
    var destinationPort: String
    var sourceIP: String
    var network: String
    var chains: [String]
    var rule: String
    var rulePayload: String
    var upload: Double
    var download: Double
    var start: String

    var totalBytes: Double { upload + download }

    var displayTarget: String {
        let target = host.isEmpty ? destinationIP : host
        if target.isEmpty { return "未知目标" }
        return destinationPort.isEmpty ? target : "\(target):\(destinationPort)"
    }

    var chainSummary: String {
        let ordered = chains.reversed()
        let text = ordered.joined(separator: " → ")
        return text.isEmpty ? "DIRECT" : text
    }

    var ruleSummary: String {
        if rulePayload.isEmpty { return rule.isEmpty ? "MATCH" : rule }
        return "\(rule) (\(rulePayload))"
    }
}

private struct ClashConnectionsSnapshot {
    var downloadTotal: Double
    var uploadTotal: Double
    var items: [ClashConnectionItem]
}

private struct ClashRuleItem: Identifiable, Equatable {
    var id: Int
    var type: String
    var payload: String
    var proxy: String
    var hitCount: Int
}

// MARK: - Clash REST 直连客户端

private struct ClashAPIClient {
    let host: String
    let port: Int
    let secret: String

    private static let testURL = "http://www.gstatic.com/generate_204"

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 15
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private func makeURL(path: String, query: [URLQueryItem] = []) throws -> URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.percentEncodedPath = path
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw URLError(.badURL)
        }
        return url
    }

    private func encodeSegment(_ raw: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private func request(
        path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        jsonBody: [String: Any]? = nil,
        timeout: TimeInterval = 8
    ) async throws -> (Data, HTTPURLResponse) {
        let url = try makeURL(path: path, query: query)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        }
        let (data, response) = try await Self.session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200..<300).contains(http.statusCode) else {
            let errMsg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            throw NSError(
                domain: "ClashAPI",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: errMsg ?? "HTTP \(http.statusCode)"]
            )
        }
        return (data, http)
    }

    func fetchOverview() async throws -> ClashOverviewSnapshot {
        async let verTask = try? request(path: "/version")
        async let cfgTask = try? request(path: "/configs")
        let (proxiesData, _) = try await request(path: "/proxies")

        var isMeta = false
        var version = ""
        if let (verData, _) = await verTask,
           let obj = try? JSONSerialization.jsonObject(with: verData) as? [String: Any] {
            isMeta = (obj["meta"] as? Bool) ?? false
            version = (obj["version"] as? String) ?? ""
        }

        var mode = "rule"
        if let (cfgData, _) = await cfgTask,
           let obj = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any],
           let m = obj["mode"] as? String, !m.isEmpty {
            mode = m.lowercased()
        }

        guard let root = try JSONSerialization.jsonObject(with: proxiesData) as? [String: Any],
              let map = root["proxies"] as? [String: [String: Any]] else {
            throw URLError(.cannotParseResponse)
        }

        var nodesByName: [String: ClashProxyNode] = [:]
        var groupsMap: [String: ClashProxyGroup] = [:]
        let groupTypes: Set<String> = ["selector", "urltest", "fallback", "loadbalance", "smart", "relay"]

        for (name, dict) in map {
            let type = (dict["type"] as? String) ?? ""
            let alive = (dict["alive"] as? Bool) ?? true
            let delay = Self.extractLatestDelay(from: dict)
            nodesByName[name] = ClashProxyNode(name: name, type: type, alive: alive, delay: delay)

            if groupTypes.contains(type.lowercased()), let all = dict["all"] as? [String], !all.isEmpty {
                let now = (dict["now"] as? String) ?? ""
                let hidden = (dict["hidden"] as? Bool) ?? false
                groupsMap[name] = ClashProxyGroup(name: name, type: type, now: now, all: all, hidden: hidden)
            }
        }

        // 按 GLOBAL.all 里的官方定义顺序排列策略组，未在 GLOBAL 里的追加到末尾。
        var orderedGroups: [ClashProxyGroup] = []
        var seen: Set<String> = []
        if let globalAll = map["GLOBAL"]?["all"] as? [String] {
            for name in globalAll {
                if name == "GLOBAL" { continue }
                if let g = groupsMap[name], !g.hidden {
                    orderedGroups.append(g)
                    seen.insert(name)
                }
            }
        }
        for name in groupsMap.keys.sorted() where !seen.contains(name) && name != "GLOBAL" {
            if let g = groupsMap[name], !g.hidden {
                orderedGroups.append(g)
                seen.insert(name)
            }
        }
        if mode == "global", let globalGroup = groupsMap["GLOBAL"] {
            orderedGroups.insert(globalGroup, at: 0)
        }

        return ClashOverviewSnapshot(
            isMeta: isMeta,
            version: version,
            mode: mode,
            groups: orderedGroups,
            nodesByName: nodesByName
        )
    }

    private static func extractLatestDelay(from dict: [String: Any]) -> Int? {
        if let history = dict["history"] as? [[String: Any]],
           let last = history.last,
           let delay = last["delay"] as? Int, delay > 0 {
            return delay
        }
        if let extra = dict["extra"] as? [String: [String: Any]] {
            for entry in extra.values {
                if let history = entry["history"] as? [[String: Any]],
                   let last = history.last,
                   let delay = last["delay"] as? Int, delay > 0 {
                    return delay
                }
            }
        }
        return nil
    }

    func setMode(_ mode: String) async throws {
        _ = try await request(path: "/configs", method: "PATCH", jsonBody: ["mode": mode])
    }

    func selectProxy(group: String, node: String) async throws {
        let seg = encodeSegment(group)
        _ = try await request(path: "/proxies/\(seg)", method: "PUT", jsonBody: ["name": node])
    }

    func testGroupDelay(group: String, nodes: [String]) async throws -> [String: Int] {
        let seg = encodeSegment(group)
        let query = [
            URLQueryItem(name: "timeout", value: "5000"),
            URLQueryItem(name: "url", value: Self.testURL)
        ]
        if let (data, _) = try? await request(path: "/group/\(seg)/delay", query: query, timeout: 12),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var out: [String: Int] = [:]
            for (k, v) in obj {
                if let n = v as? Int { out[k] = n }
                else if let n = v as? NSNumber { out[k] = n.intValue }
            }
            return out
        }

        // 兜底：若旧内核不支持 /group/{name}/delay，则并发测单节点。
        return await withTaskGroup(of: (String, Int).self) { taskGroup in
            for name in nodes.prefix(40) {
                taskGroup.addTask {
                    let ms = await self.testNodeDelay(node: name)
                    return (name, ms)
                }
            }
            var out: [String: Int] = [:]
            for await (name, ms) in taskGroup {
                out[name] = ms
            }
            return out
        }
    }

    func testNodeDelay(node: String) async -> Int {
        let seg = encodeSegment(node)
        let query = [
            URLQueryItem(name: "timeout", value: "5000"),
            URLQueryItem(name: "url", value: Self.testURL)
        ]
        guard let (data, _) = try? await request(path: "/proxies/\(seg)/delay", query: query, timeout: 7),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return 0
        }
        if let n = obj["delay"] as? Int { return n }
        if let n = obj["delay"] as? NSNumber { return n.intValue }
        return 0
    }

    func fetchConnections() async throws -> ClashConnectionsSnapshot {
        let (data, _) = try await request(path: "/connections")
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        let dlTotal = (root["downloadTotal"] as? NSNumber)?.doubleValue ?? 0
        let ulTotal = (root["uploadTotal"] as? NSNumber)?.doubleValue ?? 0
        let rawList = (root["connections"] as? [[String: Any]]) ?? []
        let items: [ClashConnectionItem] = rawList.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            let meta = (item["metadata"] as? [String: Any]) ?? [:]
            return ClashConnectionItem(
                id: id,
                host: (meta["host"] as? String) ?? "",
                destinationIP: (meta["destinationIP"] as? String) ?? "",
                destinationPort: (meta["destinationPort"] as? String) ?? "",
                sourceIP: (meta["sourceIP"] as? String) ?? "",
                network: (meta["network"] as? String) ?? "tcp",
                chains: (item["chains"] as? [String]) ?? [],
                rule: (item["rule"] as? String) ?? "",
                rulePayload: (item["rulePayload"] as? String) ?? "",
                upload: (item["upload"] as? NSNumber)?.doubleValue ?? 0,
                download: (item["download"] as? NSNumber)?.doubleValue ?? 0,
                start: (item["start"] as? String) ?? ""
            )
        }
        return ClashConnectionsSnapshot(downloadTotal: dlTotal, uploadTotal: ulTotal, items: items)
    }

    func closeConnection(id: String) async throws {
        let seg = encodeSegment(id)
        _ = try await request(path: "/connections/\(seg)", method: "DELETE")
    }

    func closeAllConnections() async throws {
        _ = try await request(path: "/connections", method: "DELETE")
    }

    func fetchRules() async throws -> [ClashRuleItem] {
        let (data, _) = try await request(path: "/rules", timeout: 12)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["rules"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return list.enumerated().map { idx, item in
            let extra = (item["extra"] as? [String: Any]) ?? [:]
            let hit = (extra["hitCount"] as? NSNumber)?.intValue ?? 0
            return ClashRuleItem(
                id: (item["index"] as? Int) ?? idx,
                type: (item["type"] as? String) ?? "",
                payload: (item["payload"] as? String) ?? "",
                proxy: (item["proxy"] as? String) ?? "",
                hitCount: hit
            )
        }
    }
}
