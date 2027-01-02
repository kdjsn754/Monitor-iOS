import SwiftUI

/// 代理（OpenClash）：功能与旧版一致，只是把信息按
/// 「状态 → 实时状态 → 控制面板 → 配置 → 检查」重排。
/// 流量和内核指标原来是两张卡，v1.28.24 合成一张「实时状态」。
/// 控制面板 v2.0.1 从「状态与操作」卡的下半段拆出来，独立成卡。
// MARK: - 代理模块导航路由（v4.4.3）

/// 「代理」这一整个标签页只用一个 `NavigationStack(path:)` + 这一个值路由记账。
///
/// 历史（别踩回去）：以前控制面板 / 代理配置用 `navigationDestination(isPresented:)` 由布尔状态推页，
/// 代理配置里的订阅编辑（`navigationDestination(item:)`）又是在这条「状态推出来的页」里再推一层。
/// 真机上这种混着状态推页的栈会丢层级：从编辑页返回时停在原地、再返回直接弹回「代理」根页，
/// 左缘侧滑也直接跳根页；而且页面被模型刷新重算时 SwiftUI 还会按 isPresented 重新对账栈。
/// 现在 push 只是 `path.append(...)`、pop 只是系统删掉最后一个元素，栈里有什么永远等于 path 里有什么，
/// 不再让 SwiftUI 自己猜。
///
/// v4.4.5：`path` 从 `[ProxyRoute]` 改为 `NavigationPath`。**类型化数组只能接 `ProxyRoute`**：
/// 控制面板里策略组行用的是 `ClashGroupRoute`（同栈第二个路由类型），`NavigationLink(value:)`
/// 往 `[ProxyRoute]` 里追加会被 NavigationStack 静默忽略——表现就是「点策略组没反应」。
/// 换成 `NavigationPath` 后同一栈内可以混放 `ProxyRoute` 与 `ClashGroupRoute`，所有 push 仍是值路由。
enum ProxyRoute: Hashable {
    case controlPanel
    case configCenter(ProxyConfigTab)
    /// nil = 添加新订阅；非 nil = 编辑这条订阅。
    case subscriptionEditor(ProxySubscription?)
}

struct ProxyView: View {
    @Environment(AppModel.self) private var model: AppModel
    /// 导航栈唯一事实来源：控制面板 / 代理配置 / 订阅编辑 / 策略组详情 全在这里进出。
    /// v4.4.5：用 `NavigationPath` 而不是 `[ProxyRoute]`，这样栈里还能放 `ClashGroupRoute`。
    @State private var path = NavigationPath()
    /// 右上角刷新的进行中标记：只用来把按钮换成转圈、拦住连点，不参与任何数据逻辑。
    @State private var refreshing = false
    /// 关闭 OpenClash 二次确认弹窗，避免误触直接断网。
    @State private var confirmStopOpenClash = false
    /// 对应状态点击启停时的提示弹窗（如已在运行点启动 / 已停止点关闭）。
    @State private var statusAlertTitle: String?
    @State private var statusAlertMessage: String?

    private var oc: OpenClashInfo { model.openClash }
    /// 只要确认装着就按运行状态上色；其余情况一律灰色（不能给「没装」和「没读过」配色）。
    private var accent: Color {
        guard oc.installed else { return .gray }
        return oc.running ? .green : .orange
    }

    /// 还在读的时候说「读取中」，读完才敢下「未检测到插件」这种结论。
    private var statusText: String {
        if oc.installed { return oc.running ? "运行中" : "已停止" }
        return model.ocStateLoaded ? "未检测到插件" : "读取中"
    }

    private var statusDetail: String {
        if !oc.installed {
            // v2.5.4（用户要求）：还没读到时这一行不写字，等待状态只交给右上角
            // 那个灰点「读取中」。但**不能返回空字符串就走人**——那行 Text 一消失，
            // 标题下面就少一行，读完再变回来又要跳一次。用空格占住这一行的高度。
            return model.ocStateLoaded ? "未检测到 OpenClash" : " "
        }
        if !oc.running { return "服务已停止，启动后可查看流量" }
        // 面板地址在「控制面板」卡里，这里改说「当前跑的是哪份配置」，
        // 不再重复一遍端口号。
        let name = oc.config.isEmpty ? "" : (oc.config as NSString).lastPathComponent
        return name.isEmpty ? "运行中" : "配置 \(name)"
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: UI.cardSpacing) {
                    heroCard
                    ProxyLiveCard()
                    // 没装插件就不出现这张卡：它只会给一个必然打不开的入口。
                    // 但「还没探测完」不等于「没装」（v2.5.1）：以前这里只认 `oc.installed`，
                    // 冷启动那两秒整张卡是隐藏的，探针一回来凭空插进来，把下面几张卡全推下去
                    // ——用户看到的就是「控制面板要等一会才闪出来」。
                    // 现在未探测完先按「连接中」渲染（`panelBadge` 本来就有这一态），
                    // 和 heroCard 里「未探测完就先把两排按钮灰着画出来」是同一个思路：
                    // 先占住位置，别让布局跳。
                    if oc.installed || !model.ocStateLoaded {
                        ProxyPanelCard {
                            path.append(ProxyRoute.controlPanel)
                        }
                    }
                    configCard
                    accessCard
                }
                .padding(.horizontal, UI.pagePadding)
                // 四页与全仓二级页统一顶部距、底距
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
            // v2.3.3：同概览页，标题和刷新钮搬进导航栏，导航栏常驻（详见 Glass.swift 的 `pageChrome`）。
            .pageChrome("代理") {
                // v2.3.14：刷新期间按钮原地换成转圈；用固定尺寸 ZStack 防切换跳动。
                ZStack {
                    if refreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        HeaderButton("arrow.triangle.2.circlepath") {
                            Task { await refresh() }
                        }
                    }
                }
                .frame(width: 38, height: 38)
            }
            // 不挂 .refreshable（v2.1.8）：导航栏整条被隐藏之后，系统下拉刷新控件
            // 没有导航栏可以依附，顶部 inset 只能由滚动视图自己估，于是下拉时内容
            // 被推下去约 60pt、松手再弹回，观感就是「页面跳一下」。这一页顶部本来
            // 就有一颗刷新按钮（PageHeader 的 arrow.triangle.2.circlepath），下拉是重复入口。
            // 刷新只在右上角按钮里做。
            // 订阅条数要显示在配置卡的副标题里，进页面就先读一次；
            // 刚连上时状态还没到、上面这一次会直接返回，所以再挂一个 onChange 补读。
            .task {
                await model.loadSubscriptions(silent: true)
                // v2.4.22：流量也自动拉一次，别让用户进页面先点一下刷新。
                // v2.4.25：改成「2 秒后再拉」——先把落盘缓存画出来（`configDisplayUsage`
                // 第一帧就能拿到），等首屏安稳了再覆盖。多次调用会互相取消重排，
                // 不会变成两次请求。
                model.scheduleAutoLoadSubscriptionUsage()
            }
            .onChange(of: model.ocStateLoaded) { _, loaded in
                guard loaded else { return }
                Task {
                    await model.loadSubscriptions(silent: true)
                    model.scheduleAutoLoadSubscriptionUsage()
                }
            }
            // v4.4.3：控制面板 / 代理配置 / 订阅编辑 全走同一条值路由（见 ProxyRoute）。
            .navigationDestination(for: ProxyRoute.self) { route in
                switch route {
                case .controlPanel:
                    // v3.9.9：控制面板改为原生 SwiftUI 适配（ClashPanelView），不再靠内置浏览器打开网页。
                    ClashPanelView()
                case .configCenter(let tab):
                    // 代理配置统一收口为一个配置中心页，不再分散两个入口互相遮掩。
                    ProxyConfigCenterView(initialTab: tab, path: $path)
                case .subscriptionEditor(let sub):
                    SubscriptionEditView(subscription: sub)
                }
            }
            .overlay {
                if confirmStopOpenClash {
                    SheetOverlay(onDismiss: { confirmStopOpenClash = false }) {
                        SheetOverlayCard {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("关闭 OpenClash？")
                                    .font(.system(size: 17, weight: .semibold))
                                Text("关闭后将停止代理内核并清除代理规则，正在进行的代理连接会中断。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: 10) {
                                SheetOverlayButton(title: "取消") {
                                    confirmStopOpenClash = false
                                }
                                SheetOverlayButton(title: "确认关闭", tint: .red) {
                                    confirmStopOpenClash = false
                                    Task { await model.stopOpenClash() }
                                }
                            }
                        }
                    }
                } else if let title = statusAlertTitle, let message = statusAlertMessage {
                    SheetOverlay(onDismiss: {
                        statusAlertTitle = nil
                        statusAlertMessage = nil
                    }) {
                        SheetOverlayCard {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(title)
                                    .font(.system(size: 17, weight: .semibold))
                                Text(message)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            SheetOverlayButton(title: "知道了", tint: .blue) {
                                statusAlertTitle = nil
                                statusAlertMessage = nil
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 刷新

    /// 右上角刷新：把「连接 → 当前页采集 → OpenClash 状态」整条走一遍。
    ///
    /// v2.3.14 修「点了没反应」：以前这里只调 `model.manualRefresh()`，而它跑的是当前页的
    /// 采集项——代理页那几项（内核指标、连接数）本来就每 2 秒自己刷，所以按下去界面上
    /// **一点变化都看不见**，既没有转圈也没数字跳。三处一起补：
    /// ① 按钮原地换成转圈（`refreshing`），先让人看见「点到了」；
    /// ② 采完再接一次 `refreshOpenClash()`——运行状态、配置文件名、面板端口这些
    ///    **不是周期项**（`PollItem.clashState` 的 `isPeriodic == false`），只有进页面那一次才读，
    ///    手动刷新正好补这一拍，也是最容易看出变化的一处；
    /// ③ `refreshing` 顺手拦掉连点，免得 SSH 串行队列里排满采集任务。
    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        // 先跑 manualRefresh：状态过期时它内部会强制重连并直接返回，
        // 那时再读 OpenClash 才是新会话上的数据。
        await model.manualRefresh()
        await model.refreshOpenClash()
        await model.loadSubscriptions(silent: true)
    }

    // MARK: - 状态、操作与控制面板

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.12))
                        .frame(width: 46, height: 46)
                    Image(systemName: "shield.lefthalf.filled")
                        .font(UI.title())
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("OpenClash")
                        .font(.system(size: 17, weight: .semibold))
                    Text(statusDetail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)
                statusPill
            }

            // v2.5.3：未探测完也按「装了」的骨架渲染，两行按钮从第一帧就在，
            // 尺寸与真实状态完全一致，探针回来只换选中高亮和能否点，高度一行都不动。
            //
            // 以前这里是 `if oc.installed` —— 冷启动那一拍 `installed` 还是 false，
            // 于是走 `loadingRow`，只有一行 44pt；探针一回来确认装了，整块换成
            // 「模式三连 + 启停三连」两行，heroCard 一下长高三十多点，下面所有卡片
            // 全被推下去。用户说的「openclash 模块也会」就是这个。
            //
            // v2.5.4（用户要求）：未探测完**不再把按钮压暗**。等待状态只由右上角那颗
            // 灰点「读取中」交代，按钮保持正常配色——灰着六颗按钮会让人以为坏了。
            // 交互仍然关着（`.disabled`），只是外观不提前示弱。
            if oc.installed || !model.ocStateLoaded {
                HStack(spacing: 6) {
                    modeButton("规则", value: "rule")
                    modeButton("全局", value: "global")
                    modeButton("直连", value: "direct")
                }
                .disabled(model.busy || !oc.running || !oc.installed)
                // 只有「已经确认装了、但内核停着」才压暗——那是真有原因。
                // 还没读到时保持 1，别让灰点之外再多一层灰。
                .opacity(model.ocStateLoaded && !oc.running ? 0.55 : 1)

                HStack(spacing: 8) {
                    actionChip("启动", icon: "play.fill", color: .blue) {
                        if model.ocStateLoaded && oc.running {
                            statusAlertTitle = "OpenClash 已在运行"
                            statusAlertMessage = "当前代理服务已处于运行状态，如需重新加载配置可点击「重启」。"
                        } else {
                            await model.startOpenClash()
                        }
                    }

                    actionChip("关闭", icon: "stop.fill", color: .red) {
                        if model.ocStateLoaded && !oc.running {
                            statusAlertTitle = "OpenClash 已关闭"
                            statusAlertMessage = "当前代理服务未在运行，无需再次关闭。"
                        } else {
                            confirmStopOpenClash = true
                        }
                    }

                    actionChip("重启", icon: "arrow.clockwise", color: .blue) {
                        await model.restartOpenClash()
                    }
                }
                .disabled(model.busy || !oc.installed)
                // 同上：只在真的在执行别的操作时压暗。
                .opacity(model.busy ? 0.55 : 1)
            } else {
                // 确认没装才说话。这一分支会把卡片变矮——那是对的，
                // 这几排按钮本来就不该出现在没装插件的机器上。
                Text("确认路由器已安装 OpenClash 插件，且 SSH 账号有权限读取 /etc/config/openclash。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    /// 状态徽标：圆点 + 文字，不套底、不套边（v2.3.13，和控制面板那枚同一套）。
    private var statusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(accent)
                .frame(width: 7, height: 7)
            Text(statusText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private func modeButton(_ title: String, value: String) -> some View {
        let selected = oc.mode == value
        return Button {
            guard !selected else { return }
            Task {
                await model.switchMode(value)
                await model.refreshOpenClash()
            }
        } label: {
            Text(title)
                .font(UI.row(selected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(
                    selected ? Color.blue.opacity(0.16) : Color.blue.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            selected ? Color.blue.opacity(0.55) : Color.blue.opacity(0.15),
                            lineWidth: 1
                        )
                }
                .foregroundStyle(selected ? Color.blue : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func actionChip(_ title: String, icon: String, color: Color,
                            action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 实时状态已独立为 ProxyLiveCard（隔离 2 秒轮询，避免 ProxyView 整页重绘）

    // MARK: - 配置

    private var configCard: some View {
        SectionCard("代理配置", icon: "doc.text", accessory: { configSummaryBadge }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 38, height: 38)
                        Image(systemName: "doc.text.fill")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.blue)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前配置文件")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(configTitle)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.primary)
                        Text(configDetail)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if !model.ocStateLoaded {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 44, height: 44)
                    } else if model.currentConfigSubscription != nil {
                        Button {
                            Task { await model.refreshCurrentSubscriptionUsage() }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color.blue.opacity(0.12))
                                    .frame(width: 30, height: 30)
                                if model.subUsageRefreshing || model.subUsageLoading {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.blue)
                                }
                            }
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("刷新订阅流量")
                        .disabled(model.busy || model.subUsageRefreshing || model.subUsageLoading)
                    }
                }

                if !(model.subsLoaded && model.currentConfigSubscription == nil) {
                    configUsageBlock
                }

                configCenterButton
            }
            .padding(11)
            .plainTile(radius: 14)
        }
    }

    @ViewBuilder
    private var configSummaryBadge: some View {
        if !model.ocStateLoaded {
            Text("读取中")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        } else if oc.configs.isEmpty {
            Text("未配置")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        } else {
            Text("\(oc.configs.count) 份配置")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var configCenterButton: some View {
        let empty = model.ocStateLoaded && oc.configs.isEmpty
        let dimmed = !model.ocStateLoaded
        return Button {
            path.append(ProxyRoute.configCenter(empty ? .subscriptions : .configs))
        } label: {
            HStack(spacing: 6) {
                Text(empty ? "添加代理订阅" : "管理配置与订阅")
                    .font(.system(size: 14, weight: .semibold))
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(Color.blue.opacity(0.13), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(.blue)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(dimmed)
        .opacity(dimmed ? 0.48 : 1)
    }

    /// 当前配置文件所属订阅的流量与到期（v2.4.21）。
    private var configUsageBlock: some View {
        let usage = model.configDisplayUsage
        return VStack(alignment: .leading, spacing: 5) {
            if let usage {
                UsageBar(usage: usage)
            } else {
                Capsule()
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .frame(height: 5)
            }

            HStack(spacing: 6) {
                if let usage {
                    Text(usage.amountText + (usage.percentText.map { "（\($0)）" } ?? ""))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    if let expire = usage.shortExpireText {
                        Text(expire)
                            .font(.system(size: 11))
                            .foregroundStyle(usage.expireColor)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                } else if model.subUsageLoading || !model.subsLoaded {
                    Text("正在读取流量…")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 4)
                } else if let error = model.subUsageError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: 4)
                } else {
                    Text("流量信息还没读到，点右上角可重试")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                }
            }

            Text(usage?.remainingText ?? "剩余 0 B")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .opacity(usage?.remainingText == nil ? 0 : 1)
                .accessibilityHidden(usage?.remainingText == nil)
        }
    }

    private var configTitle: String {
        guard model.ocStateLoaded else {
            return model.lastConfigFileName ?? "读取中…"
        }
        guard !oc.config.isEmpty else { return "未选择" }
        return (oc.config as NSString).lastPathComponent
    }

    private var configDetail: String {
        guard model.ocStateLoaded else { return "正在读取配置文件列表" }
        guard !oc.configs.isEmpty else { return "没有可用配置，点击下方添加订阅" }
        if let sub = model.currentConfigSubscription {
            let updated = sub.updatedAt.map(ProxySubscription.relative) ?? "待下载"
            return "订阅 \(sub.name) · \(updated)"
        }
        var text = "本地配置"
        if !model.subscriptions.isEmpty {
            text += " · 共 \(model.subscriptions.count) 个订阅"
        }
        return text
    }

    // MARK: - 访问检查

    private var accessCard: some View {
        SectionCard("访问检查", icon: "globe.asia.australia") {
            VStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text(lastCheckText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    if testedCount > 0 {
                        Text("\(okCount)/\(testedCount) 可达")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(okCount == testedCount ? Color.green : Color.orange)
                    }
                }

                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ], spacing: 10) {
                    ForEach(model.accessChecks) { check in
                        accessTile(check)
                    }
                }

                Button {
                    Task {
                        await model.checkAccess()
                    }
                } label: {
                    HStack(spacing: 5) {
                        if model.accessChecking {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(model.accessChecking ? "检测中…" : (testedCount == 0 ? "开始检测" : "重新检测"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .plainTile(in: Capsule())
                    .foregroundStyle(.blue)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.accessChecking || model.busy || !model.connected)
                .opacity((model.busy || !model.connected) ? 0.55 : 1)
            }
        }
    }

    private var testedCount: Int {
        model.accessChecks.filter(\.tested).count
    }

    private var okCount: Int {
        model.accessChecks.filter { $0.tested && $0.success }.count
    }

    private var lastCheckText: String {
        guard let date = model.lastAccessCheckAt else { return "还没有检测结果" }
        return "最近检测 " + Self.timeFormatter.string(from: date)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// 一个站点一格：右上角一枚小圆点，颜色就是延迟档位；下面是保留的延迟数值。
    ///
    /// 圆点以前只有「通 = 绿 / 不通 = 红」两档，延迟条又只有 3pt 高、看不出快慢。
    /// 现在把档位直接搬到圆点上（绿 ≤150 / 蓝 ≤400 / 橙 ≤800 / 红更慢或超时），
    /// 数值放大到 17pt 圆体，四格更矮更整齐，也不用再多画一条进度条。
    private func accessTile(_ check: AccessCheck) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(check.site.title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                statusDot(check)
            }

            Text(latencyText(check))
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(latencyColor(check))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .plainTile(radius: 12)
    }

    /// 小圆点：里面实心 8pt，外面一层同色淡光晕，颜色即延迟档位。
    private func statusDot(_ check: AccessCheck) -> some View {
        let color = dotColor(check)
        return ZStack {
            Circle()
                .fill(color.opacity(0.18))
                .frame(width: 16, height: 16)
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
        }
        .accessibilityLabel(dotLabel(check))
    }

    /// 绿 ≤150ms、蓝 ≤400ms、橙 ≤800ms、红 >800ms 或超时；没测过是灰的。
    private func dotColor(_ check: AccessCheck) -> Color {
        guard check.tested else { return Color(.systemGray3) }
        guard check.success else { return .red }
        if check.latency <= 150 { return .green }
        if check.latency <= 400 { return .blue }
        if check.latency <= 800 { return .orange }
        return .red
    }

    private func dotLabel(_ check: AccessCheck) -> String {
        guard check.tested else { return "还没有检测" }
        return check.success ? "延迟 \(check.latency) 毫秒" : "超时"
    }

    private func latencyText(_ check: AccessCheck) -> String {
        guard check.tested else { return "--" }
        return check.success ? "\(check.latency) ms" : "超时"
    }

    private func latencyColor(_ check: AccessCheck) -> Color {
        guard check.tested else { return .secondary }
        return check.success ? Color.primary : Color.red
    }
}

/// 代理配置页：只管配置文件。
///
/// 演变：v1.28.29 从自绘弹窗换成系统 `Form`；v2.1.0 把订阅并进来做成分段；
/// v2.1.7 把分段固定到导航栏下面、两页用 `TabView(.page)` 左右滑；
/// **v2.1.8 又把订阅整页拆出去**（用户：「订阅移到这个页面的右上角成按钮」）。
/// 现在这一页只有一件事——选一份配置并应用；订阅在右上角的按钮里。
/// 分段、`TabView(.page)`、`Tab` 枚举、`sectionTitle` 全部删掉：拿掉横向分页之后，
/// 页面结构比上一版简单，也不必再为翻页手避让行内手势。
// MARK: - 控制面板卡

/// 控制面板独立成卡，紧跟「实时状态」。
///
/// 它本来自己占一张卡，后来并进「状态与操作」当卡内下半段（理由是两边标题、图标、
/// 状态几乎是重复的）。并进去之后那张卡同时管三件事——模式切换、启停重启、面板入口，
/// 上下两半各自带按钮，读起来像两张卡被一条细线粘在一起；而且面板入口和
/// 「实时状态 / 代理配置 / 访问检查」一样是在回答「东西在哪儿看」，跟启停不是一类动作。
/// 所以再拆出来：标题行交给 `SectionCard`（`accessory` 挂「可打开 / 未运行」），
/// 卡里只剩地址和一枚整宽主按钮。
///
/// **v3.1.9：从 `ProxyView` 的计算属性改成独立 struct，别再搬回去。**
/// 写成计算属性的那些行属于 `ProxyView.body`，而这一页的数据每 2 秒回来一批——
/// body 一跑，卡里那颗整宽按钮就跟着重建一次。用户看到的正是「按钮自己在闪」
/// （2026-11-17 17:09）。提成独立视图后它有了自己的依赖集：只读
/// `openClash`（值没变就不通知，见 `applyClashPresence`）、`ocPanelReachable`
/// （只在 true/false 换边时变）、`ocStateLoaded` / `ocMetricsLoaded`（只翻一次），
/// 和 2 秒那条节奏彻底脱钩。
private struct ProxyPanelCard: View {
    @Environment(AppModel.self) private var model
    let onOpenPanel: () -> Void

    private var oc: OpenClashInfo { model.openClash }

    /// 面板这条路现在能不能真的打开：内核在跑、路由器地址已知即可直连 REST API。
    private var canOpenPanel: Bool { oc.running && model.currentProfile != nil }

    private var panelAddress: String {
        guard let host = model.currentProfile?.host else { return "未获取到地址" }
        return "\(host):\(oc.panelPort) · 原生控制面板"
    }

    /// 「面板不通」那句解释，只在「内核在跑、只是面板这条路不通」时给。
    /// 内核本来就停着的话，上面那张状态卡已经写了「已停止」，再解释一遍是重复。
    private var showsPanelWarning: Bool {
        oc.running && model.ocMetricsLoaded && !model.ocPanelReachable
    }

    var body: some View {
        SectionCard("控制面板", icon: "rectangle.on.rectangle",
                    accessory: { panelBadge }) {
            VStack(alignment: .leading, spacing: 10) {
                Text(panelAddress)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Button {
                    onOpenPanel()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "slider.horizontal.below.square.filled.and.square")
                            .font(.system(size: 13, weight: .semibold))
                        Text("打开控制面板")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        canOpenPanel ? Color.blue : Color.blue.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .foregroundStyle(canOpenPanel ? Color.white : Color.secondary)
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canOpenPanel)

                // 面板不通时把原因写在这里（v2.3.9，从「实时状态」卡搬过来）：
                // 右上角那枚「未运行」只说结论，这里补一句是端口没响应还是密码不对，
                // 顺带点明页面上的数字为什么停着不动。
                //
                // **v3.1.9：挪到按钮下面了。** 原来是夹在地址和按钮中间，而这一行是
                // 会出现/消失的（端口时通时不通就会换边），一换边按钮就上下跳十几点
                //——和「按钮自己在闪」是同一个观感。放在底下，按钮的位置只由上面
                // 两行固定内容决定。
                if showsPanelWarning {
                    Label("面板端口 \(oc.panelPort) 无响应，或面板密码不一致，数字停在旧值。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onAppear {
            if oc.running && !model.ocPanelReachable {
                model.probeOpenClashPanelDirect()
            }
        }
    }

    /// 右上角那枚徽标：面板这条路现在走到哪一步。
    ///
    /// 四种显示（v2.3.11，用户指定）——「连接中」负责两段等待，「未运行」负责两段确定：
    /// · 状态还没读到 —— 「连接中」（灰点）：还在读，先别说结论；
    /// · 内核没在跑 —— 「未运行」（橙点）：这是确定的事实；
    /// · 在跑、但面板指标第一拍还没回来 —— 「连接中」（灰点）：正在探端口；
    /// · 指标读过、端口也应了 —— 「可打开」（绿点）。
    /// 兜底（在跑、指标也读过、端口就是不应）—— 「未运行」（橙点）。
    ///
    /// 两种「连接中」都只是过渡态，不会停在那儿；灰点而不是橙点，是不想让人误以为已经坏了。
    /// 样式跟「状态与操作」卡右边那枚运行中徽标是同一套——小圆点 + 灰字 + 白底胶囊，
    /// 两个徽标在同一条竖线上，看上去是同一类信息。
    @ViewBuilder
    private var panelBadge: some View {
        if !model.ocStateLoaded {
            panelBadgeLabel("连接中", tone: .gray)
        } else if !oc.running {
            panelBadgeLabel("未运行", tone: .orange)
        } else if canOpenPanel, model.ocPanelReachable {
            panelBadgeLabel("可打开", tone: .green)
        } else if !model.ocMetricsLoaded {
            panelBadgeLabel("连接中", tone: .gray)
        } else {
            panelBadgeLabel("未运行", tone: .orange)
        }
    }

    /// 和 `statusPill` 同款：圆点表状态 + 灰字。
    ///
    /// v2.3.13：底和边一起去掉（用户「不要底色，不要让它看起来像个按钮」）。
    /// 它只是「一行状态说明」，不是能点的东西；之前套着胶囊，深色下像颗按钮。
    private func panelBadgeLabel(_ title: String, tone: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tone)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 代理配置中心（v3.8.0 重做）

enum ProxyConfigTab: String, CaseIterable, Identifiable {
    case configs
    case subscriptions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .configs: return "配置文件"
        case .subscriptions: return "订阅源"
        }
    }
}

private struct ProxyConfigCenterView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var tab: ProxyConfigTab
    /// 代理模块的导航 path（ProxyView 传进来）。配置文件行「更多」菜单里的「编辑对应订阅」
    /// 因为 Menu 里放不了 NavigationLink，只能通过 `path.append` 走同一条值路由。
    @Binding var path: NavigationPath

    @State private var pendingSwitchConfig: String?
    @State private var pendingDeleteConfig: String?
    @State private var pendingDeleteSub: ProxySubscription?
    @State private var pendingUpdate: UpdateRequest?

    struct UpdateRequest: Identifiable {
        let id = UUID()
        let targets: [ProxySubscription]
    }

    init(initialTab: ProxyConfigTab = .configs, path: Binding<NavigationPath>) {
        _tab = State(initialValue: initialTab)
        _path = path
    }

    private var oc: OpenClashInfo { model.openClash }
    private var liveApplied: String { model.currentConfigName }
    private var configs: [String] { oc.configs }
    private var enabledSubscriptions: [ProxySubscription] {
        model.subscriptions.filter(\.enabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: UI.cardSpacing) {
                ProxyConfigModeBar(
                    tab: $tab,
                    configCount: configs.count,
                    subCount: model.subscriptions.count
                )

                if let notice = model.notice {
                    NoticeRow(notice: notice)
                        .cardSurface(horizontal: 14, top: 11, bottom: 11)
                }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pagedBarBottomPadding)

            TabView(selection: $tab) {
                ScrollView {
                    VStack(spacing: UI.cardSpacing) {
                        configsPage
                    }
                    .padding(.horizontal, UI.pagePadding)
                    .padding(.top, UI.pagedBodyTopPadding)
                    .padding(.bottom, UI.pageBottomPadding)
                    .background(ScrollBounceTuning())
                }
                .scrollBounceBehavior(.basedOnSize)
                .tag(ProxyConfigTab.configs)

                ScrollView {
                    VStack(spacing: UI.cardSpacing) {
                        subscriptionsPage
                    }
                    .padding(.horizontal, UI.pagePadding)
                    .padding(.top, UI.pagedBodyTopPadding)
                    .padding(.bottom, UI.pageBottomPadding)
                    .background(ScrollBounceTuning())
                }
                .scrollBounceBehavior(.basedOnSize)
                .tag(ProxyConfigTab.subscriptions)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .pagedLeadingBack(isAtLeading: tab == .configs, onFallbackBack: { dismiss() })
        }
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("代理配置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.visible, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // v4.4.3：值路由 push（和「代理配置」共用同一条 path），不再有第二套导航状态。
                NavigationLink(value: ProxyRoute.subscriptionEditor(nil)) {
                    Image(systemName: "plus")
                }
                .navBarTint()
                .accessibilityLabel("添加订阅")
            }
        }
        .onAppear {
            model.pushSecondarySuspend()
        }
        .onDisappear {
            model.popSecondarySuspend()
        }
        .task {
            model.clearNotice()
            try? await Task.sleep(for: .milliseconds(240))
            if Task.isCancelled { return }
            await model.refreshOpenClash()
            await model.loadSubscriptions(silent: true)
            await model.loadSubscriptionUsages()
        }
        .overlay { confirmOverlays }
    }

    // MARK: - 配置文件分页

    @ViewBuilder
    private var configsPage: some View {
        currentActiveCard
        configListCard
    }

    private var currentActiveCard: some View {
        let appliedName = liveApplied.isEmpty ? "尚未选择配置" : liveApplied
        let matchedSub = liveApplied.isEmpty ? nil : matchingSubscription(forConfig: liveApplied)
        let tone: Color = oc.running ? .green : .orange

        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill((liveApplied.isEmpty ? Color.secondary : Color.blue).opacity(0.12))
                    .frame(width: 42, height: 42)
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(liveApplied.isEmpty ? Color.secondary : Color.blue)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("当前生效")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if oc.installed {
                        HStack(spacing: 4) {
                            Circle().fill(tone).frame(width: 5.5, height: 5.5)
                            Text(oc.running ? "运行中" : "已停止")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(tone)
                        }
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(tone.opacity(0.12), in: Capsule())
                    }
                }
                Text(appliedName)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(matchedSub.map { "来自订阅「\($0.name)」" }
                     ?? (liveApplied.isEmpty ? "请从下方列表选一份配置文件" : "本地配置文件"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private var configListCard: some View {
        CardPanel("全部配置", icon: "doc.on.doc",
                  trailing: configs.isEmpty ? "" : "\(configs.count) 份") {
            if configs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("路由器上还没有可用配置文件")
                        .font(UI.row(.medium))
                    Text("可以先添加机场订阅自动下载生成，或者把 .yaml 文件放进 /etc/openclash/config。")
                        .font(UI.label())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            tab = .subscriptions
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("前往添加订阅")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.blue)
                        .padding(.top, 4)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 8)
            } else {
                ForEach(Array(configs.enumerated()), id: \.element) { index, name in
                    if index > 0 { CardRule() }
                    configRow(name)
                }
            }
        }
    }

    private func configRow(_ name: String) -> some View {
        let isApplied = name == liveApplied
        let sub = matchingSubscription(forConfig: name)
        let usage = sub.flatMap { model.displayUsage(for: $0) }
        let busyRow = model.busy || (sub != nil && model.subsBusy == sub?.name)

        return HStack(spacing: 11) {
            Button {
                guard !isApplied, !model.busy else { return }
                pendingSwitchConfig = name
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: isApplied ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(isApplied ? Color.green : Color(.systemGray3))

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(name)
                                .font(UI.row(isApplied ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if isApplied {
                                Text("使用中")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.green.opacity(0.14), in: Capsule())
                            }
                        }

                        Text(configRowSubtitle(sub: sub, usage: usage))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busyRow)

            Menu {
                if !isApplied {
                    Button {
                        pendingSwitchConfig = name
                    } label: {
                        Label("设为当前配置", systemImage: "checkmark.circle")
                    }
                }
                if let sub {
                    Button {
                        triggerUpdate([sub])
                    } label: {
                        Label("更新此订阅", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        path.append(ProxyRoute.subscriptionEditor(sub))
                    } label: {
                        Label("编辑对应订阅", systemImage: "slider.horizontal.3")
                    }
                }
                Divider()
                Button(role: .destructive) {
                    pendingDeleteConfig = name
                } label: {
                    Label("删除配置文件", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .disabled(busyRow)
        }
        .padding(.vertical, 10)
    }

    private func configRowSubtitle(sub: ProxySubscription?, usage: SubscriptionUsage?) -> String {
        guard let sub else { return "本地配置文件" }
        var parts = ["订阅 \(sub.name)"]
        if let updated = sub.updatedAt {
            parts.append(ProxySubscription.relative(updated))
        } else {
            parts.append("还没下载过")
        }
        if let remaining = usage?.remainingText {
            parts.append(remaining)
        }
        return parts.joined(separator: " · ")
    }

    private func matchingSubscription(forConfig file: String) -> ProxySubscription? {
        model.subscriptions.first { $0.matchesConfigFile(file) }
    }

    // MARK: - 订阅源分页

    @ViewBuilder
    private var subscriptionsPage: some View {
        subscriptionsActionBar

        if model.subscriptions.isEmpty {
            CardPanel("还没有订阅", icon: "tray") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.subsLoaded ? "点左上方「添加订阅」，填入机场订阅链接即可自动下载生成配置文件。" : "正在读取路由器上的订阅列表…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
            }
        } else {
            // v4.1.4：卡片间距也随透明度收紧，透明壁纸下两张订阅卡不再显得隔得远。
            VStack(spacing: UI.adaptiveHorizontal(UI.cardSpacing)) {
                ForEach(model.subscriptions) { sub in
                    subscriptionCard(sub)
                }
            }
        }
    }

    private var subscriptionsActionBar: some View {
        let canUpdateAll = model.subsBusy == nil && !enabledSubscriptions.isEmpty
        return HStack(spacing: 10) {
            NavigationLink(value: ProxyRoute.subscriptionEditor(nil)) {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("添加订阅")
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(.blue)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                triggerUpdate(enabledSubscriptions)
            } label: {
                HStack(spacing: 6) {
                    if model.subsBusy != nil {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    Text(model.subsBusy == nil ? "全部更新" : "更新中…")
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(canUpdateAll ? Color.white : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(
                    canUpdateAll ? Color.blue : Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!canUpdateAll)
        }
    }

    private func subscriptionCard(_ sub: ProxySubscription) -> some View {
        let isActive = !liveApplied.isEmpty && sub.matchesConfigFile(liveApplied)
        let matchedConfigFile = configs.first { sub.matchesConfigFile($0) }
        let anyBusy = model.subsBusy != nil || model.busy
        let downloadingThis = model.subsBusy == sub.name
        let dark = colorScheme == .dark

        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sub.name)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(sub.updatedAt.map(ProxySubscription.relative) ?? "还没下载")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if isActive {
                    subStatusCapsule("当前使用", color: .green)
                } else if !sub.enabled {
                    subStatusCapsule("不参与更新", color: .secondary)
                } else {
                    subStatusCapsule("自动更新", color: .blue)
                }
            }

            CardRule()

            HStack(spacing: 8) {
                Button {
                    triggerUpdate([sub])
                } label: {
                    HStack(spacing: 5) {
                        if downloadingThis {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        Text(downloadingThis ? "更新中…" : "立即更新")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.blue)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Color.blue.opacity(dark ? 0.16 : 0.09),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(anyBusy)

                NavigationLink(value: ProxyRoute.subscriptionEditor(sub)) {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 12, weight: .medium))
                        Text("编辑")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Color.primary.opacity(dark ? 0.09 : 0.05),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(anyBusy)

                Menu {
                    if let configFile = matchedConfigFile, !isActive {
                        Button {
                            pendingSwitchConfig = configFile
                        } label: {
                            Label("设为当前配置", systemImage: "checkmark.circle")
                        }
                    }

                    Button {
                        Task { await model.setSubscriptionEnabled(sub, !sub.enabled) }
                    } label: {
                        Label(sub.enabled ? "设为不参与全部更新" : "设为参与全部更新",
                              systemImage: sub.enabled ? "pause.circle" : "play.circle")
                    }

                    Divider()

                    Button(role: .destructive) {
                        pendingDeleteSub = sub
                    } label: {
                        Label("删除订阅", systemImage: "trash")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 36)
                    .background(Color.primary.opacity(dark ? 0.09 : 0.05),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .disabled(anyBusy)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // v4.1.4：透明壁纸下卡片底板隐身，上下 padding 会变成纯空白，两张订阅卡之间显得很松。
        // 这里让上下留白跟着 cardInsetScale 一起收紧（复用水平自适应缩放，透明度越高越紧）。
        .cardSurface(top: UI.adaptiveHorizontal(14), bottom: UI.adaptiveHorizontal(12))
    }

    private func subStatusCapsule(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.12), in: Capsule())
    }

    // MARK: - 动作与确认浮层

    private func triggerUpdate(_ targets: [ProxySubscription]) {
        guard !targets.isEmpty, model.subsBusy == nil else { return }
        if !liveApplied.isEmpty, targets.contains(where: { $0.matchesConfigFile(liveApplied) }) {
            pendingUpdate = UpdateRequest(targets: targets)
        } else {
            Task { await model.updateSubscriptions(targets) }
        }
    }

    @ViewBuilder
    private var confirmOverlays: some View {
        if let target = pendingSwitchConfig {
            SheetOverlay(onDismiss: { pendingSwitchConfig = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("切换配置文件").font(.system(size: 17, weight: .semibold))
                        Text("将当前代理切换为「\(target)」。切换会重启 OpenClash 内核，网络会短暂中断约 5 秒。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingSwitchConfig = nil }
                        SheetOverlayButton(title: "立即切换", tint: .blue) {
                            let picked = target
                            pendingSwitchConfig = nil
                            Task { await model.switchConfigAndRefreshUsage(picked) }
                        }
                    }
                }
            }
        }

        if let target = pendingDeleteConfig {
            let isActive = target == liveApplied
            SheetOverlay(onDismiss: { pendingDeleteConfig = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("删除「\(target)」？").font(.system(size: 17, weight: .semibold))
                        Text(isActive
                             ? "这是当前正在使用的配置。删除文件并清空配置指针后，请重新选择一份配置文件。"
                             : "将永久删除路由器上的这份 .yaml 文件；对应的订阅条目不会被删除。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingDeleteConfig = nil }
                        SheetOverlayButton(title: "删除", tint: .red) {
                            let name = target
                            pendingDeleteConfig = nil
                            Task { await model.deleteConfigFile(name) }
                        }
                    }
                }
            }
        }

        if let sub = pendingDeleteSub {
            SheetOverlay(onDismiss: { pendingDeleteSub = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("删除订阅「\(sub.name)」？").font(.system(size: 17, weight: .semibold))
                        Text("只删除订阅条目，已下载的 \(sub.name).yaml 配置文件和当前代理运行状态不受影响。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingDeleteSub = nil }
                        SheetOverlayButton(title: "删除", tint: .red) {
                            let target = sub
                            pendingDeleteSub = nil
                            Task { await model.deleteSubscription(target) }
                        }
                    }
                }
            }
        }

        if let req = pendingUpdate {
            SheetOverlay(onDismiss: { pendingUpdate = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("会重启内核").font(.system(size: 17, weight: .semibold))
                        Text("正在使用的配置也在这次更新范围内。更新完成后会重启 OpenClash，正在进行的连接会短暂中断约 5 秒。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingUpdate = nil }
                        SheetOverlayButton(title: "仍然更新", tint: .blue) {
                            let targets = req.targets
                            pendingUpdate = nil
                            Task { await model.updateSubscriptions(targets, restart: true) }
                        }
                    }
                }
            }
        }
    }
}

/// 顶栏胶囊双分段切换条（对齐无线页 `WifiModeBar`）。
private struct ProxyConfigModeBar: View {
    @Binding var tab: ProxyConfigTab
    let configCount: Int
    let subCount: Int

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var indicator

    var body: some View {
        let store = BackgroundImageStore.shared
        let fillAlpha = store.surfaceFillAlpha
        let dark = colorScheme == .dark
        let trayColor = dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.055)
        let activeFill = dark
            ? Color.blue.opacity(0.26)
            : Color.white.opacity(max(0.28, fillAlpha))

        HStack(spacing: 3) {
            ForEach(ProxyConfigTab.allCases) { item in
                let on = item == tab
                let count = item == .configs ? configCount : subCount
                Button {
                    if tab != item {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            tab = item
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(item.title)
                            .font(.system(size: 13.5, weight: on ? .semibold : .medium))
                            .foregroundStyle(on ? Color.primary : Color.secondary)
                        if count > 0 {
                            Text("\(count)")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(on ? Color.blue : Color.secondary)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(
                                    (on ? Color.blue : Color.secondary).opacity(0.12),
                                    in: Capsule()
                                )
                        }
                    }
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
                                .matchedGeometryEffect(id: "proxyTabPill", in: indicator)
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

/// 添加 / 编辑订阅。v2.1.7 起两个入口都是 push 进来的独立页（原来是弹窗），
/// 左上角交给系统返回箭头，不再自绘「取消」。
///
/// 保存写的是一整条 UCI 段（名称、地址、UA、启用），提交后回列表；
/// 下载不在保存时做——「立即更新」与「全部更新」才真正去拉。
private struct SubscriptionEditView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let subscription: ProxySubscription?

    private static let defaultExcludeOptions = ["到期", "流量", "套餐", "官网"]

    @State private var name: String
    @State private var address: String
    @State private var ua: String
    @State private var enabled: Bool
    @State private var keywords: String
    @State private var excludeKeywords: String
    @State private var defaultExcludeKeywords: Set<String>
    @State private var saving = false

    init(subscription: ProxySubscription?) {
        self.subscription = subscription
        _name = State(initialValue: subscription?.name ?? "")
        _address = State(initialValue: subscription?.address ?? "")
        _ua = State(initialValue: subscription?.ua ?? "clash-verge/v2.4.5")
        _enabled = State(initialValue: subscription?.enabled ?? true)
        _keywords = State(initialValue: (subscription?.keywords ?? []).joined(separator: "\n"))
        _excludeKeywords = State(initialValue: (subscription?.excludeKeywords ?? []).joined(separator: "\n"))
        // 新建订阅默认全选 4 项常见无效节点词；编辑已有订阅按路由器当前配置精确回显
        if let subscription {
            _defaultExcludeKeywords = State(initialValue: Set(subscription.defaultExcludeKeywords))
        } else {
            _defaultExcludeKeywords = State(initialValue: Set(Self.defaultExcludeOptions))
        }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Text("名称")
                        .frame(width: 72, alignment: .leading)
                    TextField("例如 吹雪云", text: $name)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                .adaptiveRowBackground()

                VStack(alignment: .leading, spacing: 6) {
                    Text("订阅地址")
                    TextEditor(text: $address)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 76)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .scrollContentBackground(.hidden)
                        .overlay(alignment: .topLeading) {
                            if address.isEmpty {
                                Text("一行一个地址")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 8)
                                    .allowsHitTesting(false)
                            }
                        }
                }
                .adaptiveRowBackground()

                HStack(spacing: 8) {
                    Text("User-Agent")
                        .frame(width: 96, alignment: .leading)
                    TextField("clash-verge/v2.4.5", text: $ua)
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                .adaptiveRowBackground()
            } header: {
                Text("订阅")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let problem = nameProblem, !name.isEmpty {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    Text("一行一个地址。名称会成为配置文件名（如 吹雪云.yaml），不能带引号或斜杠，也不能和已有订阅重名。")
                }
            }

            // 节点筛选：关键词可能写三四行，塞在编辑页里只能看见两行，所以单独一页。
            Section {
                NavigationLink {
                    KeywordEditor(title: "包含关键词",
                                  hint: "命中才保留。留空就是不筛，所有节点都留下。",
                                  placeholder: "每行一个，例如 香港",
                                  exampleEffect: "名字里同时有这两个词，才保留",
                                  text: $keywords)
                } label: {
                    summary("包含关键词", keywords)
                }
                .adaptiveRowBackground()
                NavigationLink {
                    KeywordEditor(title: "排除关键词",
                                  hint: "命中就丢掉。留空就是不排除。",
                                  placeholder: "每行一个，例如 过期",
                                  exampleEffect: "名字里同时有这两个词，就排除",
                                  text: $excludeKeywords)
                } label: {
                    summary("排除关键词", excludeKeywords)
                }
                .adaptiveRowBackground()

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("排除无效节点")
                            .font(.system(size: 15))
                        Spacer()
                        Text(defaultExcludeKeywords.isEmpty ? "未选" : "已选 \(defaultExcludeKeywords.count) 项")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 8) {
                        ForEach(Self.defaultExcludeOptions, id: \.self) { option in
                            let selected = defaultExcludeKeywords.contains(option)
                            Button {
                                if selected {
                                    defaultExcludeKeywords.remove(option)
                                } else {
                                    defaultExcludeKeywords.insert(option)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(selected ? .blue : .secondary)
                                    Text(option)
                                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                        .foregroundStyle(selected ? .blue : .primary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(selected ? Color.blue.opacity(0.14) : Color.primary.opacity(0.06))
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(selected ? Color.blue.opacity(0.38) : Color.clear, lineWidth: 0.8)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 3)
                .adaptiveRowBackground()
            } header: {
                Text("节点筛选")
            } footer: {
                Text("一行一个关键词；用 & 连接表示必须同时包含（新加坡&奈飞）；多行之间是「或」，不区分大小写。"
                     + "筛选发生在路由器下载完之后，所以要重新更新一次订阅才看得到效果。")
            }

            Section {
                Toggle("参与「全部更新」", isOn: $enabled)
                    .blueSwitch()
                    .adaptiveRowBackground()
            } footer: {
                Text("关闭后仅跳过「全部更新」，已下载的配置文件和当前运行状态都不受影响。"
                     + "点右上角「" + (subscription == nil ? "添加" : "保存")
                     + "」后会立刻从路由器下载一次，约 10~30 秒。")
            }

            if subscription != nil {
                Section {
                    Button {
                        Task { await saveAndUpdate(keepOpen: true) }
                    } label: {
                        HStack {
                            Text(model.subsBusy != nil ? "正在从路由器下载…" : "重新下载一次")
                            Spacer()
                            if model.subsBusy != nil {
                                ProgressView().controlSize(.mini)
                            }
                        }
                        // 行内文字按钮＝主色（`ButtonStyles.swift` 第③类）。
                        // 不写这句的话，它跟着环境 tint 是蓝的，和网络页那一批不一致。
                        .foregroundStyle(.primary)
                    }
                    .disabled(model.subsBusy != nil || saving || !canSave)
                    .adaptiveRowBackground()
                } footer: {
                    Text("改完不点右上角也行：这里同样会先保存再下载。约 10~30 秒。")
                }
            }

            if let notice = model.notice {
                Section {
                    NoticeRow(notice: notice)
                        .clearRowBackground()
                }
            }
        }
        .themedFormBackground()
        // v4.4.2：本页是值路由推出来的（顶栏「+」那颗链接为了把图标压成主色挂了
        // `.navBarTint()`＝`.tint(.primary)`，会顺着链接传进目标页）。这里显式把环境 tint 拉回蓝，
        // 保证表单里的开关、链接与主色按钮和以前一致。
        .tint(.blue)
        .navigationTitle(subscription == nil ? "添加订阅" : "编辑订阅")
        .navigationBarTitleDisplayMode(.inline)
        // 与「代理配置」页同样两件事：把被上层藏起来的导航栏要回来（右滑返回才在），
        // 底栏保持显示（v2.1.16）。
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.visible, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // 新添加的那条：这个按钮同时会把配置下载下来，叫「添加」更贴近实际动作。
                Button(subscription == nil ? "添加" : "保存") {
                    Task { await saveAndUpdate(keepOpen: false) }
                }
                .disabled(!canSave || saving || model.subsBusy != nil)
                .navBarTint()
            }
        }
        .onAppear { model.clearNotice() }
    }

    /// 筛选摘要：右侧只给条数，不下拉一长串关键词——那一列太窄，写不下也看不清。
    private func summary(_ title: String, _ text: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(countLabel(text))
                .foregroundStyle(.secondary)
        }
    }

    private func countLabel(_ text: String) -> String {
        let n = keywordLines(text).count
        return n == 0 ? "空" : "\(n) 条"
    }

    // MARK: - 保存

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func keywordLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 名称的三个硬条件：非空、不带引号斜杠、不和别的订阅重名。
    private var nameProblem: String? {
        guard !trimmedName.isEmpty else { return "名称不能为空" }
        if trimmedName.contains("'") || trimmedName.contains("/") || trimmedName.contains("\\") {
            return "名称不能带引号或斜杠"
        }
        if model.subscriptionNameTaken(trimmedName, excluding: subscription?.id) {
            return "已经有同名订阅"
        }
        return nil
    }

    private var canSave: Bool {
        nameProblem == nil && !trimmedAddress.isEmpty
    }

    /// 保存并立刻重新下载一次。
    ///
    /// 用户定的规矩是「保存后就自动重新下载」，因为筛的是下载下来的节点：
    /// 只写进 UCI 不下载，界面上什么都看不出变化——这正是 v2.1.0「点了没反应」的观感。
    /// 保存成功就关页面回列表（列表里能看到「刚刚更新」）；失败则留在本页，把原因摊在下面。
    private func saveAndUpdate(keepOpen: Bool) async {
        guard canSave, !saving else { return }
        saving = true
        let isEditing = subscription != nil
        let orderedDefaultExcludes = Self.defaultExcludeOptions.filter { defaultExcludeKeywords.contains($0) }
        let saved = await model.saveSubscription(
            id: subscription?.id, name: trimmedName, address: trimmedAddress,
            ua: ua, enabled: enabled,
            keywords: keywordLines(keywords), excludeKeywords: keywordLines(excludeKeywords),
            defaultExcludeKeywords: orderedDefaultExcludes
        )
        saving = false
        guard let saved else { return }

        // 替换的正是当前在跑的那份：不重启内核等于白更新。
        let isActive = !model.currentConfigName.isEmpty && saved.matchesConfigFile(model.currentConfigName)
        let verb = isEditing ? "更新" : "添加"
        let initLogs = ["已\(verb)订阅配置【\(saved.name)】到路由器，开始下载并校验配置文件…"]
        if !keepOpen {
            dismiss()
            Task {
                try? await Task.sleep(for: .milliseconds(220))
                await model.updateSubscriptions([saved], restart: isActive, initialLogs: initLogs)
            }
        } else {
            await model.updateSubscriptions([saved], restart: isActive, initialLogs: initLogs)
        }
    }
}

/// 关键词编辑页：整页一个大输入框，够写、看得清。
private struct KeywordEditor: View {
    let title: String
    let hint: String
    let placeholder: String
    let exampleEffect: String
    @Binding var text: String

    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .frame(minHeight: 160)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focused)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(placeholder)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    .adaptiveRowBackground()
            } header: {
                Text(title)
            } footer: {
                Text(hint)
            }

            Section {
                Text("新加坡&奈飞")
                    .font(.system(size: 15, design: .monospaced))
                    .adaptiveRowBackground()
                Text(exampleEffect)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .adaptiveRowBackground()
            } header: {
                Text("写法")
            } footer: {
                Text("多行之间是「或」。改完点返回，再点上一页的「保存」才会写进路由器。")
            }
        }
        .themedFormBackground()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focused = true }
    }
}

/// 弹窗里的结果条。不用系统 alert / 横幅：sheet 里锚点会算错，而且它盖不住键盘。
struct NoticeRow: View {
    let notice: Notice

    private var tint: Color {
        switch notice.kind {
        case .ok: return .green
        case .fail: return .red
        case .info: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label {
                Text(notice.title)
                    .font(.system(size: 12, weight: .semibold))
            } icon: {
                Image(systemName: notice.symbol)
                    .font(.system(size: 12))
            }
            .foregroundStyle(tint)

            if !notice.detail.isEmpty {
                Text(notice.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }
}

/// 用量条（v2.4.21 从 `SubscriptionListView` 抽出来）。
///
/// 抽的原因很实在：配置卡在 `ProxyView`、订阅列表在 `SubscriptionListView`，
/// 两个不同的 struct，私有方法互相看不见——上一版把调用写进配置卡就直接编译不过
/// （`cannot find 'usageBar' in scope`）。宽度按**已用**比例走，不限量时只画一段淡色。
private struct UsageBar: View {
    let usage: SubscriptionUsage

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(uiColor: .tertiarySystemFill))
                Capsule()
                    .fill(usage.barColor)
                    .frame(width: max(4, proxy.size.width * (usage.fraction ?? 0)))
            }
        }
        .frame(height: 5)
    }
}

extension SubscriptionUsage {
    /// 绿 → 橙 → 红：和网页后台的高/中/低三档同一个意思，阈值按已用比例。
    var barColor: Color {
        guard let fraction else { return .blue }
        if fraction >= 0.9 { return .red }
        if fraction >= 0.7 { return .orange }
        return .green
    }

    /// 到期时间：一周内变橙，过期变红，其余用次级灰。
    var expireColor: Color {
        guard let left = daysLeft() else { return .secondary }
        if left == 0 { return .red }
        if left <= 7 { return .orange }
        return .secondary
    }
}

/// OpenClash 实时状态独立卡片：将每 2 秒跳变的 `ocMetrics` 隔离在局部视图里，避免触发 `ProxyView` 整页重算。
private struct ProxyLiveCard: View {
    @Environment(AppModel.self) private var model: AppModel

    private var oc: OpenClashInfo { model.openClash }
    private var metrics: OpenClashMetrics { model.ocMetrics }
    private var liveLoading: Bool {
        !model.ocStateLoaded || (oc.installed && oc.running && !model.ocMetricsLoaded)
    }

    var body: some View {
        SectionCard("实时状态", icon: "waveform.path.ecg") {
            VStack(spacing: 0) {
                trafficRow
                    .padding(.bottom, 13)

                CardRule()

                statsGrid
                    .padding(.top, 12)
            }
        }
    }

    private var trafficRow: some View {
        let inactive = model.ocStateLoaded && (!oc.installed || !oc.running)
        return HStack(spacing: 0) {
            rateColumn("下载", value: formatSpeed(metrics.download),
                       total: formatBytes(Double(metrics.downloadTotal)),
                       icon: "arrow.down.circle.fill", color: .blue,
                       loading: liveLoading)

            CardVerticalRule()

            rateColumn("上传", value: formatSpeed(metrics.upload),
                       total: formatBytes(Double(metrics.uploadTotal)),
                       icon: "arrow.up.circle.fill", color: .purple,
                       loading: liveLoading)
                .padding(.leading, 14)
        }
        .opacity(inactive ? 0.65 : 1)
    }

    private func rateColumn(_ label: String, value: String, total: String,
                            icon: String, color: Color,
                            loading: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(label, systemImage: icon)
                .font(.system(size: 12))
                .foregroundStyle(color)
            LoadedSwap(loaded: !loading) {
                Text(value)
                    .font(.system(size: 22, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } placeholder: {
                SkeletonBar(width: 86, height: 20, radius: 7)
                    .frame(height: 27, alignment: .leading)
            }
            LoadedSwap(loaded: !loading) {
                Text("累计 \(total)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } placeholder: {
                SkeletonBar(width: 68, height: 10)
                    .frame(height: 13, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statsGrid: some View {
        let loading = liveLoading
        let inactive = model.ocStateLoaded && (!oc.installed || !oc.running)
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                statCell("连接数", "\(metrics.connections)",
                         icon: "point.3.connected.trianglepath.dotted", color: .teal,
                         loading: loading)
                CardVerticalRule()
                statCell("内存", formatBytes(Double(metrics.memory)),
                         icon: "memorychip", color: .indigo,
                         loading: loading)
                    .padding(.leading, 14)
            }
            .padding(.vertical, 8)

            CardRule()

            HStack(spacing: 0) {
                statCell("CPU", String(format: "%.1f%%", metrics.cpu),
                         icon: "cpu", color: .blue,
                         loading: loading)
                CardVerticalRule()
                statCell("负载", String(format: "%.1f%%", metrics.load),
                         icon: "speedometer", color: .purple,
                         loading: loading)
                    .padding(.leading, 14)
            }
            .padding(.vertical, 8)
        }
        .opacity(inactive ? 0.65 : 1)
    }

    private func statCell(_ label: String, _ value: String,
                          icon: String, color: Color,
                          loading: Bool = false) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 15)

            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                LoadedSwap(loaded: !loading) {
                    Text(value)
                        .font(.system(size: 15, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                } placeholder: {
                    SkeletonBar(width: 44, height: 13)
                        .frame(height: 18, alignment: .leading)
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
