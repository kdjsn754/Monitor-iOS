import SwiftUI
import UIKit
import Observation

// MARK: - 原生 Clash / Mihomo 控制面板（v4.2.5 彻底重构；v4.3.4 拆页隔离重算）

/// 代理控制面板主视图：
/// - 顶栏固定三段浮游胶囊 + `TabView(.page)` 左右手势切换「代理 ↔ 连接 ↔ 规则」；
/// - 三个分页各自是独立子视图（`ClashProxiesPage` / `ClashConnectionsPage` / `ClashRulesPage`），
///   数据与加载逻辑收在 `ClashPanelModel`（`@Observable`）。切页只改 `activeTab`，父视图 body
///   只重建胶囊和 TabView 壳，三页内容不跟着重算；连接页 2 秒轮询也只刷新连接页自己；
/// - 代理页采用统一的策略组列表大卡（零行内测速按钮，彻底杜绝误触测速），点行 push 进入全屏节点二级页；
/// - 节点二级页右上角提供明确的「测速 / 停止」按钮，内置搜索、按延迟排序、隐藏超时与清爽单列节点列表；
/// - 连接页与规则页均收口为「精简筛选栏 + 统一大列表卡」，在全透明壁纸下依然清晰利落。
@MainActor
struct ClashPanelView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var store = ClashPanelModel()
    @State private var activeTab: ClashPanelTab = .proxies
    @Namespace private var tabNS

    var body: some View {
        @Bindable var bind = store

        VStack(spacing: 0) {
            VStack(spacing: 10) {
                tabBar

                if let err = store.errorText, !err.isEmpty {
                    ErrorBanner(text: err) {
                        store.errorText = nil
                    }
                }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pagedBarBottomPadding)

            TabView(selection: $activeTab) {
                ClashProxiesPage(store: store)
                    .tag(ClashPanelTab.proxies)

                ClashConnectionsPage(store: store)
                    .tag(ClashPanelTab.connections)

                ClashRulesPage(store: store)
                    .tag(ClashPanelTab.rules)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .pagedLeadingBack(isAtLeading: activeTab == .proxies, onFallbackBack: { dismiss() })
        }
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("控制面板")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard !store.loading else { return }
                    let tab = activeTab
                    Task { await store.reloadCurrentTab(tab) }
                } label: {
                    ZStack {
                        if store.loading {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .frame(width: 24, height: 24)
                }
                .navBarTint()
                .disabled(store.loading)
                .accessibilityLabel("刷新控制面板")
            }
        }
        .navigationDestination(item: $bind.selectedGroupName) { groupName in
            if let group = store.groups.first(where: { $0.name == groupName }) {
                ClashGroupDetailView(
                    group: group,
                    nodesByName: store.nodesByName,
                    isTestingGroup: store.testingGroups.contains(group.name),
                    testingNodes: store.testingNodes,
                    delaySession: (store.delayTestSession?.groupName == group.name) ? store.delayTestSession : nil,
                    onSelectNode: { node in
                        await store.selectNode(group: group.name, node: node)
                    },
                    onStartTest: {
                        store.startGroupDelayTest(group)
                    },
                    onCancelTest: {
                        store.cancelDelayTest()
                    },
                    onTestSingleNode: { node in
                        await store.testSingleNodeDelay(node)
                    }
                )
            }
        }
        .onAppear {
            store.model = model
            model.pushSecondarySuspend()
        }
        .onDisappear {
            store.cancelDelayTest()
            model.popSecondarySuspend()
        }
        .overlay {
            if store.confirmCloseAll {
                SheetOverlay(onDismiss: { store.confirmCloseAll = false }) {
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
                            SheetOverlayButton(title: "取消") { store.confirmCloseAll = false }
                            SheetOverlayButton(title: "全部断开", tint: .red) {
                                store.confirmCloseAll = false
                                Task { await store.closeAllConnections() }
                            }
                        }
                    }
                }
            }
        }
        .task(id: activeTab) {
            store.model = model
            switch activeTab {
            case .proxies:
                if !store.loaded {
                    try? await Task.sleep(for: .milliseconds(100))
                    if Task.isCancelled { return }
                    await store.loadProxiesOverview()
                }
            case .connections:
                // 先等分页转场动画走完再拉数据，避免请求在动画期间返回、触发列表重排掉帧
                try? await Task.sleep(for: .milliseconds(260))
                if Task.isCancelled || activeTab != .connections { return }
                await store.loadConnections(silent: true)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    if Task.isCancelled || activeTab != .connections { break }
                    if !store.connPaused {
                        await store.loadConnections(silent: true)
                    }
                }
            case .rules:
                if !store.rulesLoaded {
                    try? await Task.sleep(for: .milliseconds(260))
                    if Task.isCancelled || activeTab != .rules { return }
                    await store.loadRules(silent: true)
                }
            }
        }
    }

    // MARK: - 顶部三段浮游胶囊

    private var tabBar: some View {
        let bgStore = BackgroundImageStore.shared
        let fillAlpha = bgStore.surfaceFillAlpha
        let dark = colorScheme == .dark
        let trayColor = dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.055)
        let activeFill = dark
            ? Color.blue.opacity(0.26)
            : Color.white.opacity(max(0.28, fillAlpha))

        return HStack(spacing: 3) {
            ForEach(ClashPanelTab.allCases) { item in
                let on = item == activeTab

                Button {
                    if activeTab != item {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            activeTab = item
                        }
                    }
                } label: {
                    Text(item.title)
                        .font(.system(size: 13.5, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background {
                            if on {
                                Capsule()
                                    .fill(activeFill)
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(dark ? Color.blue.opacity(0.32) : Color.black.opacity(0.06),
                                                          lineWidth: 0.6)
                                    }
                                    .shadow(color: Color.black.opacity(dark ? 0.18 : 0.05), radius: 3, y: 1)
                                    .matchedGeometryEffect(id: "clashTab", in: tabNS)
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
}

// MARK: - 分页模型（@Observable：只有读取了对应属性的页面才会随该属性变化重算）

@MainActor
@Observable
private final class ClashPanelModel {
    /// 由 `ClashPanelView` 在出现时注入，访问路由器地址 / Clash 端口 / 密钥与全局通知。
    var model: AppModel?

    // 代理页
    var groups: [ClashProxyGroup] = []
    var nodesByName: [String: ClashProxyNode] = [:]
    var groupSearch = ""
    var selectedGroupName: String?
    var testingGroups: Set<String> = []
    var testingNodes: Set<String> = []
    var delayTestSession: DelayTestSession?
    @ObservationIgnored private var delayTestTask: Task<Void, Never>?
    /// 每次开始/取消测速自增；旧任务收尾时凭它判断自己是否仍是「当前测速」，避免把新测速的状态抹掉。
    @ObservationIgnored private var delayTestToken = 0

    // 连接页
    var connections: [ClashConnectionItem] = []
    var connDownloadTotal: Double = 0
    var connUploadTotal: Double = 0
    var connSearch = ""
    var connSort: ClashConnSort = .traffic
    var connPaused = false
    var expandedConnIDs: Set<String> = []
    var confirmCloseAll = false

    // 规则页
    var rules: [ClashRuleItem] = []
    var rulesLoaded = false
    var ruleSearch = ""
    var ruleDisplayLimit = 200

    // 公共
    var loading = false
    var loaded = false
    var errorText: String?

    private var apiClient: ClashAPIClient? {
        guard let host = model?.currentProfile?.host, !host.isEmpty else { return nil }
        let panelPort = model?.openClash.panelPort ?? 0
        let port = panelPort > 0 ? panelPort : 9090
        return ClashAPIClient(host: host, port: port, secret: model?.openClash.secret ?? "")
    }

    // MARK: - 延迟穿透解析

    func resolvedDelay(for nodeName: String, depth: Int = 0) -> Int? {
        guard !nodeName.isEmpty, depth < 5 else { return nil }
        if let node = nodesByName[nodeName], let d = node.delay {
            return d
        }
        if let subGroup = groups.first(where: { $0.name == nodeName }), !subGroup.now.isEmpty {
            return resolvedDelay(for: subGroup.now, depth: depth + 1)
        }
        return nil
    }

    // MARK: - 数据加载与控制操作

    func reloadCurrentTab(_ tab: ClashPanelTab) async {
        switch tab {
        case .proxies:
            await loadProxiesOverview()
        case .connections:
            await loadConnections(silent: false)
        case .rules:
            await loadRules()
        }
    }

    func loadProxiesOverview() async {
        guard let client = apiClient else {
            errorText = "未获取到路由器地址"
            return
        }
        loading = true
        defer { loading = false }
        do {
            let snap = try await client.fetchOverview()
            groups = snap.groups
            nodesByName = snap.nodesByName
            loaded = true
            errorText = nil
        } catch {
            errorText = "连接控制面板失败：\(error.localizedDescription)"
        }
    }

    func selectNode(group: String, node: String) async {
        guard let client = apiClient else { return }
        do {
            try await client.selectProxy(group: group, node: node)
            if let idx = groups.firstIndex(where: { $0.name == group }) {
                groups[idx].now = node
            }
            errorText = nil
        } catch {
            errorText = "切换节点失败：\(error.localizedDescription)"
        }
    }

    func startGroupDelayTest(_ group: ClashProxyGroup) {
        guard let client = apiClient else {
            errorText = "未获取到路由器地址，无法测速"
            return
        }
        delayTestTask?.cancel()
        delayTestToken &+= 1
        let token = delayTestToken

        let filteredTargets = group.all.filter { name in
            guard let node = nodesByName[name] else { return true }
            return !node.isBuiltin
        }
        let targets = filteredTargets.isEmpty ? group.all : filteredTargets
        guard !targets.isEmpty else { return }

        delayTestSession = DelayTestSession(
            groupName: group.name,
            totalCount: targets.count,
            completedCount: 0,
            successCount: 0,
            timeoutCount: 0,
            finished: false,
            indeterminate: true
        )
        testingGroups.insert(group.name)

        let groupName = group.name
        delayTestTask = Task {
            defer {
                // 只有「当前这次」测速收尾时才清理「测速中」标记；旧任务（已取消/被新测速取代）不许动
                if delayTestToken == token {
                    testingGroups.remove(groupName)
                }
            }

            // 1) 首选：让内核一次性并发测完整组（Mihomo /group/{name}/delay，一个请求，耗时约等于单个节点超时）
            let bulk = await client.testGroupDelay(node: groupName, timeoutMs: 5000)
            if Task.isCancelled || delayTestToken != token { return }

            if let bulk, targets.contains(where: { bulk[$0] != nil }) {
                applyBulkDelayResults(bulk, targets: targets)
            } else {
                // 2) 内核不支持该接口或请求失败：退化为逐节点并发（8 路滚动补位）
                if var session = delayTestSession {
                    session.indeterminate = false
                    delayTestSession = session
                }
                await runNodeByNodeDelayTest(client: client, targets: targets, token: token)
            }

            guard !Task.isCancelled, delayTestToken == token else { return }
            if var session = delayTestSession {
                session.finished = true
                session.indeterminate = false
                delayTestSession = session
            }
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, delayTestToken == token else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                if delayTestToken == token {
                    delayTestSession = nil
                }
            }
        }
    }

    /// 把整组测速结果一次性写回（只改一次 nodesByName / delayTestSession，避免逐行重算）。
    private func applyBulkDelayResults(_ results: [String: Int], targets: [String]) {
        var dict = nodesByName
        var success = 0
        var timeout = 0
        for name in targets {
            let ms = max(results[name] ?? 0, 0)
            if ms > 0 { success += 1 } else { timeout += 1 }
            if var node = dict[name] {
                node.delay = ms
                dict[name] = node
            }
        }
        nodesByName = dict
        if var session = delayTestSession {
            session.completedCount = targets.count
            session.successCount = success
            session.timeoutCount = timeout
            session.indeterminate = false
            delayTestSession = session
        }
    }

    /// 逐节点并发测速（退化路径）：8 路并发、滚动补位，每完成一个立刻刷新进度与节点延迟。
    private func runNodeByNodeDelayTest(client: ClashAPIClient, targets: [String], token: Int) async {
        let maxConcurrent = 8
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
                if Task.isCancelled || delayTestToken != token {
                    taskGroup.cancelAll()
                    break
                }
                if var session = delayTestSession {
                    session.completedCount = min(session.completedCount + 1, session.totalCount)
                    if ms > 0 { session.successCount += 1 } else { session.timeoutCount += 1 }
                    delayTestSession = session
                }
                if var node = nodesByName[name] {
                    node.delay = ms
                    nodesByName[name] = node
                }
                if nextIndex < targets.count {
                    let nextName = targets[nextIndex]
                    nextIndex += 1
                    taskGroup.addTask {
                        let nextMs = await client.testNodeDelay(node: nextName)
                        return (nextName, nextMs)
                    }
                }
            }
        }
    }

    func cancelDelayTest() {
        delayTestTask?.cancel()
        delayTestTask = nil
        delayTestToken &+= 1
        if let groupName = delayTestSession?.groupName {
            testingGroups.remove(groupName)
        }
        delayTestSession = nil
    }

    func testSingleNodeDelay(_ nodeName: String) async {
        guard let client = apiClient else { return }
        guard !testingNodes.contains(nodeName) else { return }
        testingNodes.insert(nodeName)
        defer { testingNodes.remove(nodeName) }
        let ms = await client.testNodeDelay(node: nodeName)
        if var node = nodesByName[nodeName] {
            node.delay = ms
            nodesByName[nodeName] = node
        }
    }

    func loadConnections(silent: Bool) async {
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

    func closeConnection(id: String) async {
        guard let client = apiClient else { return }
        do {
            try await client.closeConnection(id: id)
            connections.removeAll { $0.id == id }
        } catch {
            errorText = "断开连接失败：\(error.localizedDescription)"
        }
    }

    func closeAllConnections() async {
        guard let client = apiClient else { return }
        do {
            try await client.closeAllConnections()
            connections = []
            model?.notice = Notice(kind: .ok, title: "已断开全部连接", detail: "活跃会话列表已清空。")
        } catch {
            errorText = "断开全部连接失败：\(error.localizedDescription)"
        }
    }

    func loadRules(silent: Bool = false) async {
        guard let client = apiClient else { return }
        if !silent { loading = true }
        defer { if !silent { loading = false } }
        do {
            rules = try await client.fetchRules()
            rulesLoaded = true
            errorText = nil
        } catch {
            errorText = "读取分流规则失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 分页 1：代理策略组（统一列表大卡，零行内测速误触）

@MainActor
private struct ClashProxiesPage: View {
    @Bindable var store: ClashPanelModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                proxiesContent
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var filteredGroups: [ClashProxyGroup] {
        let kw = store.groupSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return store.groups }
        return store.groups.filter {
            $0.name.lowercased().contains(kw) || $0.now.lowercased().contains(kw)
        }
    }

    @ViewBuilder
    private var proxiesContent: some View {
        if !store.loaded && store.loading {
            clashLoadingCard("正在连接控制面板…")
        } else if store.groups.isEmpty {
            clashEmptyCard(icon: "square.stack.3d.up.slash",
                           title: "未读取到策略组",
                           subtitle: "请确认 OpenClash 正在运行且控制面板端口可达，然后点右上角刷新。")
        } else {
            if store.groups.count > 6 {
                ClashSearchField(text: $store.groupSearch, placeholder: "搜索策略组或当前节点")
                    .cardSurface(horizontal: 12, top: 8, bottom: 8)
            }

            let list = filteredGroups
            if list.isEmpty {
                clashEmptyCard(icon: "magnifyingglass",
                               title: "没有匹配的策略组",
                               subtitle: "换个关键词试试。")
            } else {
                CardPanel("策略组", icon: "square.stack.3d.up", trailing: "\(list.count) 组") {
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, group in
                        if index > 0 { CardRule() }
                        proxyGroupRow(group)
                    }
                }
            }
        }
    }

    /// 策略组单行：左侧组名+中文类型+当前节点，右侧纯展示延迟与箭头（不放测速按钮，彻底零误触）。
    private func proxyGroupRow(_ group: ClashProxyGroup) -> some View {
        let delay = store.resolvedDelay(for: group.now)
        let isTesting = store.testingGroups.contains(group.name)

        return Button {
            store.selectedGroupName = group.name
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(group.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(group.typeLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06),
                                        in: Capsule())
                    }

                    HStack(alignment: .top, spacing: 5) {
                        Circle()
                            .fill(group.now.isEmpty ? Color.secondary.opacity(0.4) : Color.blue)
                            .frame(width: 5.5, height: 5.5)
                            .padding(.top, 5)
                        Text(group.now.isEmpty ? "未选择" : group.now)
                            .font(.system(size: 12.5))
                            .foregroundStyle(group.now.isEmpty ? Color.secondary : Color.blue)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    if isTesting {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.blue)
                    } else if let delay {
                        Text(ClashDelayStyle.label(delay))
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(ClashDelayStyle.color(delay))
                    } else {
                        Text("\(group.all.count) 项")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 分页 2：活跃连接（精简控制卡 + 统一列表大卡）

@MainActor
private struct ClashConnectionsPage: View {
    @Bindable var store: ClashPanelModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                connectionsContent
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var filteredConnections: [ClashConnectionItem] {
        let kw = store.connSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base: [ClashConnectionItem] = kw.isEmpty ? store.connections : store.connections.filter { item in
            item.displayTarget.lowercased().contains(kw)
                || item.sourceIP.lowercased().contains(kw)
                || item.chainSummary.lowercased().contains(kw)
                || item.ruleSummary.lowercased().contains(kw)
        }
        switch store.connSort {
        case .traffic:
            return base.sorted { $0.totalBytes > $1.totalBytes }
        case .recent:
            return base.sorted { $0.start > $1.start }
        }
    }

    @ViewBuilder
    private var connectionsContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 6) {
                    Text("\(store.connections.count)")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text("条活跃连接")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                HStack(spacing: 10) {
                    HStack(spacing: 3) {
                        Text("↓").foregroundStyle(.blue)
                        Text(formatBytes(store.connDownloadTotal))
                    }
                    HStack(spacing: 3) {
                        Text("↑").foregroundStyle(.purple)
                        Text(formatBytes(store.connUploadTotal))
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
            }

            ClashSearchField(text: $store.connSearch, placeholder: "搜索域名、IP、来源或策略")

            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    ForEach(ClashConnSort.allCases) { item in
                        let sel = (store.connSort == item)
                        Button {
                            store.connSort = item
                        } label: {
                            Text(item.title)
                                .font(.system(size: 12, weight: sel ? .semibold : .medium))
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
                .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05), in: Capsule())

                Spacer(minLength: 4)

                Button {
                    store.connPaused.toggle()
                    if !store.connPaused {
                        Task { await store.loadConnections(silent: true) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.connPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10))
                        Text(store.connPaused ? "继续" : "暂停")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(store.connPaused ? Color.orange : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        (store.connPaused ? Color.orange : Color.primary)
                            .opacity(colorScheme == .dark ? 0.16 : 0.08),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                Button {
                    guard !store.connections.isEmpty else { return }
                    store.confirmCloseAll = true
                } label: {
                    Text("清空")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(store.connections.isEmpty ? Color.secondary : Color.red)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            (store.connections.isEmpty ? Color.primary : Color.red)
                                .opacity(colorScheme == .dark ? 0.16 : 0.10),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(store.connections.isEmpty)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()

        let list = filteredConnections
        if list.isEmpty {
            clashEmptyCard(icon: "link.badge.plus",
                           title: store.connections.isEmpty ? "当前没有活跃连接" : "无匹配连接",
                           subtitle: store.connections.isEmpty ? "设备产生网络访问后将在此实时显示。" : "尝试更换搜索关键词。")
        } else {
            CardPanel("连接明细", icon: "point.3.connected.trianglepath.dotted", trailing: "\(list.count) 条") {
                ForEach(Array(list.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { CardRule() }
                    connectionRow(item)
                }
            }
        }
    }

    private func connectionRow(_ item: ClashConnectionItem) -> some View {
        let expanded = store.expandedConnIDs.contains(item.id)
        let dark = colorScheme == .dark

        return VStack(alignment: .leading, spacing: 6) {
            // 第一行：目标主机（最多 2 行完整展示）+ 右上角断开钮
            HStack(alignment: .top, spacing: 8) {
                Text(item.displayTarget)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(expanded ? 4 : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    Task { await store.closeConnection(id: item.id) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(dark ? 0.09 : 0.05), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("断开 \(item.displayTarget)")
            }

            // 第二行：完整策略链（独立占行，不再与来源 IP 互相挤压）
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.blue)
                    .padding(.top, 2)
                Text(item.chainSummary)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.blue)
                    .lineLimit(expanded ? 3 : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 第三行：左侧协议 + 来源 IP，右侧上下行流量
            HStack(spacing: 6) {
                Text(item.network.uppercased())
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(dark ? 0.10 : 0.06), in: Capsule())

                if !item.sourceIP.isEmpty {
                    Text(item.sourceIP)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: 7) {
                    Text("↓\(formatBytes(item.download))")
                        .foregroundStyle(.primary)
                    Text("↑\(formatBytes(item.upload))")
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .fixedSize()
            }

            // 点按展开完整详情（命中规则、目标 IP、一键复制）
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    if !item.destinationIP.isEmpty && item.destinationIP != item.host {
                        Text("目标 IP：\(item.destinationIP)\(item.destinationPort.isEmpty ? "" : ":\(item.destinationPort)")")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text("命中规则：\(item.ruleSummary)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text("总流量：\(formatBytes(item.totalBytes))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = item.displayTarget
                        } label: {
                            Label("复制目标", systemImage: "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.blue)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(dark ? 0.06 : 0.04),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.18)) {
                if expanded {
                    store.expandedConnIDs.remove(item.id)
                } else {
                    store.expandedConnIDs.insert(item.id)
                }
            }
        }
    }
}

// MARK: - 分页 3：分流规则（精简搜索 + 统一列表大卡）

@MainActor
private struct ClashRulesPage: View {
    @Bindable var store: ClashPanelModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                rulesContent
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pagedBodyTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var filteredRules: [ClashRuleItem] {
        let kw = store.ruleSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return store.rules }
        return store.rules.filter {
            $0.payload.lowercased().contains(kw)
                || $0.proxy.lowercased().contains(kw)
                || $0.type.lowercased().contains(kw)
        }
    }

    @ViewBuilder
    private var rulesContent: some View {
        if !store.rulesLoaded && store.loading {
            clashLoadingCard("正在读取分流规则…")
        } else if store.rules.isEmpty {
            clashEmptyCard(icon: "list.bullet.rectangle",
                           title: "暂无分流规则",
                           subtitle: "内核当前未上报规则列表。")
        } else {
            ClashSearchField(text: $store.ruleSearch, placeholder: "搜索域名、规则类型或目标策略")
                .cardSurface(horizontal: 12, top: 8, bottom: 8)

            let matched = filteredRules
            let shown = Array(matched.prefix(store.ruleDisplayLimit))

            if shown.isEmpty {
                clashEmptyCard(icon: "magnifyingglass",
                               title: "无匹配规则",
                               subtitle: "尝试更换搜索关键词。")
            } else {
                CardPanel("分流规则", icon: "list.bullet.rectangle", trailing: "\(matched.count) 条") {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, rule in
                        if index > 0 { CardRule() }
                        ruleRow(rule)
                    }

                    if matched.count > shown.count {
                        CardRule()
                        Button {
                            store.ruleDisplayLimit += 200
                        } label: {
                            Text("加载更多（剩余 \(matched.count - shown.count) 条）")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.blue)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func ruleRow(_ rule: ClashRuleItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(rule.payload.isEmpty ? rule.type : rule.payload)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    Text(rule.type)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    if rule.hitCount > 0 {
                        Text("命中 \(rule.hitCount)")
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(rule.proxy)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.blue)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.blue.opacity(colorScheme == .dark ? 0.16 : 0.09), in: Capsule())
        }
        .padding(.vertical, 9)
    }
}

// MARK: - 通用占位卡（三个分页共用）

@ViewBuilder
private func clashLoadingCard(_ text: String) -> some View {
    HStack(spacing: 10) {
        ProgressView().controlSize(.small)
        Text(text)
            .font(.system(size: 13.5))
            .foregroundStyle(.secondary)
        Spacer()
    }
    .cardSurface()
}

@ViewBuilder
private func clashEmptyCard(icon: String, title: String, subtitle: String) -> some View {
    VStack(spacing: 8) {
        Image(systemName: icon)
            .font(.system(size: 26))
            .foregroundStyle(.secondary)
        Text(title)
            .font(.system(size: 15, weight: .semibold))
        Text(subtitle)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 22)
    .cardSurface()
}

// MARK: - 顶部分页枚举（原嵌套在 ClashPanelView 内，拆页后提到文件级）

private enum ClashPanelTab: String, CaseIterable, Identifiable {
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

private enum ClashConnSort: String, CaseIterable, Identifiable {
    case traffic
    case recent

    var id: String { rawValue }
    var title: String { self == .traffic ? "按流量" : "按最新" }
}

// MARK: - 独立策略组节点二级页（全屏清晰视野 + 明确测速按钮 + 零误触）

private struct ClashGroupDetailView: View {
    let group: ClashProxyGroup
    let nodesByName: [String: ClashProxyNode]
    let isTestingGroup: Bool
    let testingNodes: Set<String>
    let delaySession: DelayTestSession?
    let onSelectNode: (String) async -> Void
    let onStartTest: () -> Void
    let onCancelTest: () -> Void
    let onTestSingleNode: (String) async -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var search = ""
    @State private var sortByDelay = false
    @State private var hideTimeout = false

    private var visibleNodes: [String] {
        let kw = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = group.all.filter { name in
            if !kw.isEmpty && !name.lowercased().contains(kw) {
                return false
            }
            if hideTimeout, name != group.now {
                if let d = nodesByName[name]?.delay, d <= 0 {
                    return false
                }
            }
            return true
        }
        if sortByDelay {
            list.sort { a, b in
                let da = nodesByName[a]?.delay
                let db = nodesByName[b]?.delay
                let ra = da.map { $0 > 0 ? $0 : 2_000_000 } ?? 1_000_000
                let rb = db.map { $0 > 0 ? $0 : 2_000_000 } ?? 1_000_000
                if ra != rb { return ra < rb }
                return a.localizedStandardCompare(b) == .orderedAscending
            }
        }
        return list
    }

    private var aliveCount: Int {
        group.all.filter { name in
            guard let node = nodesByName[name] else { return false }
            if let d = node.delay { return d > 0 }
            return node.alive
        }.count
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                controlHeaderCard

                let list = visibleNodes
                if list.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 24))
                            .foregroundStyle(.secondary)
                        Text("没有匹配的节点")
                            .font(.system(size: 15, weight: .semibold))
                        Text("尝试清空搜索词或关闭「隐藏超时」。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .cardSurface()
                } else {
                    CardPanel(group.isSelectable ? "全部节点（点按切换）" : "节点列表（自动选择组）",
                              icon: "server.rack",
                              trailing: "\(list.count)/\(group.all.count)") {
                        ForEach(Array(list.enumerated()), id: \.element) { index, nodeName in
                            if index > 0 { CardRule() }
                            nodeRow(nodeName)
                        }
                    }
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
        .navigationTitle(group.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.visible, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if isTestingGroup {
                        onCancelTest()
                    } else {
                        onStartTest()
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isTestingGroup {
                            ProgressView().controlSize(.mini)
                            Text("停止")
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text("测速")
                        }
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                }
                .navBarTint()
                .accessibilityLabel(isTestingGroup ? "停止测速" : "测速 \(group.name)")
            }
        }
    }

    private var controlHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前使用 · \(group.typeLabel)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(group.now.isEmpty ? "未选择" : group.now)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                Text("可用 \(aliveCount)/\(group.all.count)")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if group.all.count > 6 {
                ClashSearchField(text: $search, placeholder: "搜索节点名称")
            }

            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        sortByDelay.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(sortByDelay ? "按延迟排序" : "默认排序")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(sortByDelay ? Color.blue : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        (sortByDelay ? Color.blue : Color.primary)
                            .opacity(colorScheme == .dark ? 0.16 : 0.08),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        hideTimeout.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: hideTimeout ? "eye.slash.fill" : "eye")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("隐藏超时")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(hideTimeout ? Color.blue : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        (hideTimeout ? Color.blue : Color.primary)
                            .opacity(colorScheme == .dark ? 0.16 : 0.08),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)
            }

            if let session = delaySession {
                let total = max(session.totalCount, 1)
                let completed = min(session.completedCount, total)
                VStack(alignment: .leading, spacing: 5) {
                    if session.indeterminate && !session.finished {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("正在测速 · 共 \(session.totalCount) 个节点…")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Spacer(minLength: 0)
                        }
                    } else {
                        ProgressView(value: Double(completed), total: Double(total))
                            .tint(session.finished ? .green : .blue)
                        HStack {
                            Text(session.finished
                                 ? "测速完成 · 可用 \(session.successCount) · 超时 \(session.timeoutCount)"
                                 : "正在测速 \(completed)/\(total)…")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Spacer()
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func nodeRow(_ nodeName: String) -> some View {
        let isSelected = group.now == nodeName
        let node = nodesByName[nodeName]
        let delay = node?.delay
        let isTestingThis = testingNodes.contains(nodeName)

        return Button {
            guard group.isSelectable, !isSelected else { return }
            Task { await onSelectNode(nodeName) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isSelected ? Color.blue : Color(.systemGray3))

                VStack(alignment: .leading, spacing: 2) {
                    Text(nodeName)
                        .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.blue : Color.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    if let shortType = node?.shortType, !shortType.isEmpty {
                        Text(shortType)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isTestingThis {
                    ProgressView().controlSize(.mini).tint(.blue)
                } else if let delay {
                    Text(ClashDelayStyle.label(delay))
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(ClashDelayStyle.color(delay))
                } else {
                    Text("--")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if group.isSelectable && !isSelected {
                Button {
                    Task { await onSelectNode(nodeName) }
                } label: {
                    Label("切换到此节点", systemImage: "checkmark.circle")
                }
            }
            Button {
                Task { await onTestSingleNode(nodeName) }
            } label: {
                Label("测试此节点延迟", systemImage: "bolt")
            }
            Button {
                UIPasteboard.general.string = nodeName
            } label: {
                Label("复制节点名称", systemImage: "doc.on.doc")
            }
        }
    }
}

// MARK: - 公共搜索栏与延迟色标

private struct ClashSearchField: View {
    @Binding var text: String
    let placeholder: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .font(.system(size: 13.5))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private enum ClashDelayStyle {
    static func label(_ delay: Int) -> String {
        delay > 0 ? "\(delay) ms" : "超时"
    }

    static func color(_ delay: Int) -> Color {
        if delay <= 0 { return .red }
        if delay <= 150 { return .green }
        if delay <= 400 { return .blue }
        if delay <= 800 { return .orange }
        return .red
    }
}

// MARK: - Clash REST 数据模型

private struct DelayTestSession: Equatable {
    let groupName: String
    var totalCount: Int
    var completedCount: Int
    var successCount: Int
    var timeoutCount: Int
    var finished = false
    /// true = 整组并发请求阶段：进度不可逐个跳，界面显示加载指示（不分步显示进度条）
    var indeterminate = false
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
        // 默认每主机 6 条连接，逐节点测速 8 路并发会排队；放宽到 12
        cfg.httpMaximumConnectionsPerHost = 12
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

    /// 一次性测整组（Mihomo `GET /group/{name}/delay`：内核并发测所有成员，总耗时约等于单个节点超时）。
    /// 返回节点名 → 延迟毫秒（0/缺失 = 超时）；返回 nil 表示内核不支持（非 Meta 内核/老版本）或请求失败，由调用方退化逐节点。
    func testGroupDelay(node group: String, timeoutMs: Int = 5000) async -> [String: Int]? {
        let seg = encodeSegment(group)
        let query = [
            URLQueryItem(name: "timeout", value: "\(timeoutMs)"),
            URLQueryItem(name: "url", value: Self.testURL)
        ]
        let httpTimeout = TimeInterval(timeoutMs) / 1000 + 3
        guard let (data, _) = try? await request(path: "/group/\(seg)/delay", query: query, timeout: httpTimeout),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var out: [String: Int] = [:]
        for (k, v) in obj {
            if let n = v as? Int { out[k] = n }
            else if let n = v as? NSNumber { out[k] = n.intValue }
        }
        return out.isEmpty ? nil : out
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
