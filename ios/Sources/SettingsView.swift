import SwiftUI
import UIKit
import PhotosUI

/// 设置页：顶部一张「路由器」卡把当前连接、切换、新建、编辑、网页后台全收进去，
/// 下面依次是外观（浅/深主题 + 自定义背景）、自动化、概览模块、关于、断开。
/// （v3.1.7：「采集与刷新」整张卡与它的二级页都删了，刷新间隔固定 2 秒。）
struct SettingsView: View {
    @Environment(AppModel.self) private var model: AppModel
    /// v3.8.14：从系统浏览器 / 别的 App 关掉指示灯再回来时，靠这个把状态重读一次。
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmLogout = false
    @State private var confirmReboot = false
    @State private var editorRoute: ConnectionEditorRoute?
    @State private var webPanelTarget: PanelTarget?
    /// v3.6.3：点「打开路由器网页后台」先弹这个，选官方后台还是 LuCI。
    @State private var showPanelChoice = false
    /// 切换连接的半屏选择器（自绘，不再用系统的列表/菜单）。
    @State private var showSwitcher = false
    /// v3.8.15：打开内置网页后台时是否自动填入当前连接凭据（默认开启并持久化）。
    @AppStorage("webPanelAutoLogin") private var autoFillWebLogin = true
    // 背景卡的选图 / 裁切 / 透明度状态全在 `BackgroundCard` 自己身上：
    // 那一块会弹系统相册选择器，不能跟着本页的刷新一起重建（见文件末尾它的注释）。

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: UI.cardSpacing) {
                    routerCard
                        // 三个弹窗挂在同一个视图上容易互相抢，网页后台这张挂到卡片上。
                        // fullScreenCover（v2.3.5，用户要求全屏）：和代理页控制面板一致。
                        // v3.8.14：关闭时重读指示灯——用户很可能就是进网页后台把灯关掉的。
                        .fullScreenCover(item: $webPanelTarget, onDismiss: {
                            Task { await model.refreshLedState() }
                        }) { target in
                            PanelView(target: target)
                                .environment(model)
                                .preferredColorScheme(.light)
                        }
                    AppearanceCard()
                    featuresCard
                    aboutCard
                    dangerCard
                }
                .padding(.horizontal, UI.pagePadding)
                // v2.3.3：标题和刷新钮搬进导航栏（见 `pageChrome`），内容从栏下面开始。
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
            // v2.3.14：刷新钮删掉（用户要求）。这一页没有会过期的数据——连接由轮询维护，
            // 退出登录是独立按钮；那颗刷新键按下去只是白跑一轮采集。
            // （v3.1.7 起「刷新频率」那张卡也没了，节奏固定在 2 秒。）
            .pageChrome("设置")
            .sheet(item: $editorRoute) { route in
                ConnectionEditorView(profile: route.profile)
                    .id(route.id)
                    // v2.4.6：sheet 自带一层不透明材质，不清掉的话壁纸只露在收起动画里。
                    .presentationBackground(Color.clear)
            }
            // 裁壁纸的全屏页跟着背景卡走（v2.4.11）：取消要能退回相册接着挑，
            // 呈现方和被呈现方放在同一处，状态才不会脱节。见 `BackgroundCard`。
            .sheet(isPresented: $showSwitcher) {
                RouterSwitcherSheet()
                    .environment(model)
                    .presentationBackground(Color.clear)
            }
            // v2.4.18：确认框自绘。iOS 26 把系统 `confirmationDialog` 锚到页面上方
            // （看着像个贴歪的气泡，底部按钮行还露在外面），和 FanControl / 设备面板
            // 同一个毛病，那两处早就换成 `SheetOverlay` 了，这里跟上。
            .overlay {
                if confirmLogout {
                    SheetOverlay(onDismiss: { confirmLogout = false }) {
                        SheetOverlayCard {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("断开并清除密码？")
                                    .font(.system(size: 17, weight: .semibold))
                                Text("退出后需要重新输入密码才能连接，保存的监控设置不会丢。")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            HStack(spacing: 10) {
                                SheetOverlayButton(title: "取消") { confirmLogout = false }
                                SheetOverlayButton(title: "断开并清除", tint: .red) {
                                    confirmLogout = false
                                    Task { await model.logout() }
                                }
                            }
                        }
                    }
                } else if confirmReboot {
                    SheetOverlay(onDismiss: { confirmReboot = false }) {
                        SheetOverlayCard {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("重启路由器？")
                                    .font(.system(size: 17, weight: .semibold))
                                Text("路由器将立即重启，Wi-Fi 与当前监控连接会中断约 1–2 分钟后自动恢复。")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            HStack(spacing: 10) {
                                SheetOverlayButton(title: "取消") { confirmReboot = false }
                                SheetOverlayButton(title: "立即重启", tint: .orange) {
                                    confirmReboot = false
                                    Task { await model.rebootRouter() }
                                }
                            }
                        }
                    }
                }
            }
            .task {
                await model.refreshLedState()
            }
            .onChange(of: model.connected) { _, isConnected in
                if isConnected {
                    Task { await model.refreshLedState() }
                }
            }
            // v3.8.14：回前台重读一次。用户可能在手机浏览器 / 另一台设备上把灯关了，
            // 切回来时设置页还在（TabView 不会重跑 `.task`），不重读就一直显示旧状态。
            // 只在停在这一页时做，别的页面不需要为它跑一条 SSH。
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, model.activePage == .settings else { return }
                Task { await model.refreshLedState() }
            }
            // v3.6.8：重新设计网页后台选择弹窗：磨砂玻璃主卡 + 双色磁贴 + 端口胶囊 + 轻圆关闭钮 + 快捷修改端口。
            .overlay {
                if showPanelChoice, let profile = model.currentProfile {
                    WebPanelChoiceOverlay(
                        routerName: routerTitle,
                        profile: profile,
                        autoFillCredentials: $autoFillWebLogin,
                        onSelect: { kind in openWebPanel(kind) },
                        onEditPorts: {
                            showPanelChoice = false
                            openEditor(profile)
                        },
                        onDismiss: { showPanelChoice = false }
                    )
                    .transition(.opacity)
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: showPanelChoice)
        }
    }

    /// 关掉浮层、按选中的那一页开全屏 WebView。
    ///
    /// 两个动作放在同一次点击里：浮层只是页面上的一个 `overlay` 层，
    /// 不是 modal presentation，不会和 `fullScreenCover` 抢。
    private func openWebPanel(_ kind: RouterWebKind) {
        guard let url = model.routerWebURL(kind) else { return }
        showPanelChoice = false
        webPanelTarget = PanelTarget(
            url: url,
            title: kind.title,
            autoLoginUser: model.currentProfile?.user,
            autoLoginPassword: model.currentPassword,
            autoFillOnLoad: autoFillWebLogin
        )
    }

    // MARK: - 路由器（当前连接 + 网页入口 + 三项快捷操作）

    /// 连接主卡片（v3.8.7）：
    /// 头部采用左右均衡两行排版（左设备名与地址，右状态胶囊与独立端口微胶囊），
    /// 操作区将「切换 / 新建 / 编辑」三按钮排在整宽「打开网页后台」主按钮上方。
    private var routerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.blue.opacity(0.10))
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.blue.opacity(0.22), lineWidth: 1)
                        RouterGlyph(size: 32)
                    }
                    .frame(width: 50, height: 50)

                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                        .offset(x: 2, y: 2)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("路由器，\(statusLabel)")

                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(routerTitle)
                            .font(.system(size: 18, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        Spacer(minLength: 6)

                        Text(statusLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background {
                                Capsule()
                                    .fill(statusColor.opacity(0.16))
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(statusColor.opacity(0.28), lineWidth: 0.5)
                                    }
                            }
                    }

                    HStack(spacing: 6) {
                        Text(routerEndpointText)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                            .truncationMode(.middle)

                        Spacer(minLength: 6)

                        if let profile = model.currentProfile, !configuredWebKinds.isEmpty {
                            HStack(spacing: 5) {
                                ForEach(configuredWebKinds, id: \.self) { kind in
                                    switch kind {
                                    case .official:
                                        portBadge("官方 :\(profile.configuredOfficialPort ?? profile.officialPortValue)", tint: .blue)
                                    case .luci:
                                        portBadge("LuCI :\(profile.configuredLuciPort ?? profile.webPortValue)", tint: .teal)
                                    }
                                }
                            }
                            .fixedSize()
                        }
                    }
                }
            }

            CardRule()

            HStack(spacing: 8) {
                actionTile("切换连接", icon: "arrow.left.arrow.right",
                           enabled: !model.profiles.isEmpty) {
                    showSwitcher = true
                }
                actionTile("新建连接", icon: "plus") {
                    openEditor(nil)
                }
                actionTile("编辑连接", icon: "pencil",
                           enabled: model.currentProfile != nil) {
                    openEditor(model.currentProfile ?? model.profiles.first)
                }
            }

            Button {
                let kinds = configuredWebKinds
                if kinds.count == 1, let only = kinds.first {
                    openWebPanel(only)
                } else if kinds.count > 1 {
                    showPanelChoice = true
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .font(.system(size: 15, weight: .semibold))
                    Text(webButtonTitle)
                        .font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    canOpenWeb ? Color.blue : Color.blue.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
                .foregroundStyle(canOpenWeb ? Color.white : Color.secondary)
                .cardTapShape()
            }
            .buttonStyle(.plain)
            .disabled(!canOpenWeb)

            if let error = model.errorMessage {
                ErrorBanner(text: error) { model.clearError() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func portBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background {
                Capsule()
                    .fill(tint.opacity(0.15))
                    .overlay {
                        Capsule()
                            .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
                    }
            }
    }

    private var configuredWebKinds: [RouterWebKind] {
        model.currentProfile?.configuredWebKinds ?? []
    }

    private var canOpenWeb: Bool {
        model.currentProfile != nil && !configuredWebKinds.isEmpty
    }

    private var webButtonTitle: String {
        if configuredWebKinds.count == 1, let only = configuredWebKinds.first {
            return only == .official ? "打开官方网页后台" : "打开 LuCI 网页后台"
        }
        return "打开路由器网页后台"
    }

    private var routerTitle: String {
        guard let profile = model.currentProfile else { return "还没有连接" }
        return model.connectionName(for: profile)
    }

    private var routerEndpointText: String {
        guard let profile = model.currentProfile else {
            return "点「新建连接」填地址和密码"
        }
        return "\(profile.user)@\(profile.host):\(profile.port)"
    }

    /// 三个等宽紧致操作块：图标在上、文字在下。
    private func actionTile(_ title: String, icon: String,
                            enabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .label))
                    .frame(height: 18)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(uiColor: .label))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .rowTile(radius: 12)
            .cardTapShape()
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    /// 图标角标：正在连新连接时旧会话还在，别让绿点骗人。
    private var statusColor: Color {
        if model.connecting { return .blue }
        return model.connected ? .green : .orange
    }

    private var statusLabel: String {
        if model.connecting { return "正在连接" }
        return model.connected ? "已连接" : model.status
    }

    private func openEditor(_ profile: RouterProfile?) {
        editorRoute = profile.map(ConnectionEditorRoute.edit) ?? .new
    }

    // MARK: - 功能设置（指示灯 + 定时任务 + 概览卡片布局 + 重启路由器）

    /// 将原两张单行空壳卡收口进同一张「功能设置」卡（v3.8.6），减少卡片碎片感；
    /// v3.8.12 加入「路由器指示灯」即时开关与「重启路由器」快捷操作。
    private var featuresCard: some View {
        SectionCard("功能设置", icon: "slider.horizontal.3") {
            VStack(spacing: 8) {
                // v3.8.14：三种状态分开画，别再用一条 `!ledLoaded || ledSupported`。
                // 旧写法在「已连接但还没读回状态」时就把 `ledEnabled`（默认 true）画出来，
                // 读回来是关的再跳一次——用户看到的就是「一打开软件，指示灯从开变成关」。
                if !model.connected {
                    // 离线：保留上一行的位置与文案（整行 45% 透明度），让人知道有这么个开关。
                    ledControlRow
                    CardRule(leading: 44)
                } else if !model.ledLoaded {
                    // 在线但还没回读：骨架行，等高不跳。
                    ledSkeletonRow
                    CardRule(leading: 44)
                } else if model.ledSupported {
                    ledControlRow
                    CardRule(leading: 44)
                }

                NavigationLink {
                    ScheduleView()
                } label: {
                    settingsNavRow(
                        title: "定时任务",
                        subtitle: automationSubtitle,
                        icon: "calendar.badge.clock",
                        tint: .blue,
                        badge: automationBadge
                    )
                }
                .buttonStyle(.plain)

                CardRule(leading: 44)

                NavigationLink {
                    ModuleSettingsView()
                } label: {
                    settingsNavRow(
                        title: "概览卡片布局",
                        subtitle: "显示或隐藏卡片、拖动排序",
                        icon: "square.grid.2x2",
                        tint: .blue,
                        badge: nil
                    )
                }
                .buttonStyle(.plain)

                CardRule(leading: 44)

                // v3.11.0：U 盘文件管理（用户 2026-12-17 要求「管 Router 上插的 U 盘/移动硬盘」）。
                // 列表/网格切换、看大图、下载（密文自动解密）、重命名、新建文件夹、删除。
                NavigationLink {
                    USBFileView()
                } label: {
                    settingsNavRow(
                        title: "U 盘文件",
                        subtitle: "浏览、下载、管理路由器上的 U 盘文件",
                        icon: "externaldrive.fill",
                        tint: .blue,
                        badge: nil
                    )
                }
                .buttonStyle(.plain)

                CardRule(leading: 44)

                rebootControlRow
            }
        }
    }

    /// 状态还没读回来时的占位：几何尺寸与 `ledControlRow` 一致（32pt 图标、两行字、右侧开关），
    /// 换行时不推挤下面的「定时任务」。
    private var ledSkeletonRow: some View {
        HStack(spacing: 12) {
            SkeletonBar(width: 32, height: 32, radius: 9)
            VStack(alignment: .leading, spacing: 6) {
                SkeletonBar(width: 88, height: 12)
                SkeletonBar(width: 152, height: 9)
            }
            Spacer(minLength: 6)
            SkeletonBar(width: 44, height: 26, radius: 13)
        }
        .padding(.vertical, 4)
    }

    private var ledControlRow: some View {
        // v3.8.13：卡片里四个图标统一用同一个蓝（用户要求），状态靠 lightbulb.fill /
        // lightbulb.slash 区分，不再用橙色表示「已点亮」——橙色在这一行会显得像警告。
        let iconTint = Color.blue
        let subtitle: String = {
            if model.ledBusy { return "正在应用指示灯设置…" }
            if !model.connected { return "需先连接路由器" }
            return model.ledEnabled ? "当前已点亮，点击立即熄灭" : "当前已熄灭，点击立即恢复"
        }()

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(iconTint.opacity(0.12))
                Image(systemName: model.ledEnabled ? "lightbulb.fill" : "lightbulb.slash")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(iconTint)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text("路由器指示灯")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.primary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if model.ledBusy {
                ProgressView()
                    .controlSize(.small)
            }

            Toggle("", isOn: Binding(
                get: { model.ledEnabled },
                set: { newValue in
                    Task { await model.setLedEnabled(newValue) }
                }
            ))
            .labelsHidden()
            .blueSwitch()
            .disabled(!model.connected || model.ledBusy)
        }
        .padding(.vertical, 4)
        .opacity(model.connected ? 1.0 : 0.45)
    }

    private var rebootControlRow: some View {
        let canReboot = model.connected && !model.rebootingRouter
        let subtitle = model.rebootingRouter
            ? "正在发送重启指令…"
            : (model.connected ? "断开连接并重启设备（约 1–2 分钟）" : "需先连接路由器")

        return Button {
            confirmReboot = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.blue)
                }
                .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text("重启路由器")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if model.rebootingRouter {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canReboot)
        .opacity(canReboot ? 1.0 : 0.45)
    }

    private func settingsNavRow(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        badge: String?
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(tint.opacity(0.12))
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.primary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if let badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(tint.opacity(0.12), in: Capsule())
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var automationBadge: String? {
        guard model.schedule.loaded, model.schedule.activeCount > 0 else { return nil }
        return "\(model.schedule.activeCount) 项"
    }

    private var automationSubtitle: String {
        guard model.schedule.loaded else { return "指示灯、定时重启、Wi-Fi 定时" }
        let count = model.schedule.activeCount
        return count == 0 ? "指示灯、定时重启、Wi-Fi 定时" : "已启用 \(count) 项定时任务"
    }

    // MARK: - 关于

    /// 精简两行：应用版本 + 连接方式（异常兼容窗口时临时多出一行说明）。
    private var aboutCard: some View {
        SectionCard("关于", icon: "info.circle") {
            VStack(spacing: 9) {
                infoRow("应用版本", appVersion == "—" ? "—" : "v\(appVersion)")
                CardRule()
                infoRow("连接方式", "SSH 直连")
                if let note = compatWindowNote {
                    CardRule()
                    VStack(alignment: .leading, spacing: 4) {
                        infoRow("显示适配", "未铺满", color: .orange)
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(.tertiaryLabel))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("系统按打包用的 SDK 决定窗口档位，用 Xcode 27（iOS 27 SDK）重新打包即可铺满。")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(.tertiaryLabel))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    /// 兼容窗口的判断：逻辑尺寸比「原生像素 ÷ 缩放」小一圈，就是被系统塞进旧尺寸窗口了。
    /// 这时屏幕上下（个别机型还有左右）会留黑边，App 自己铺不出去。
    private var compatWindowNote: String? {
        guard let screen = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first?.screen else { return nil }
        let native = screen.nativeBounds.size
        let physical = CGSize(width: native.width / screen.nativeScale,
                              height: native.height / screen.nativeScale)
        let logical = screen.bounds.size
        guard physical.width - logical.width > 1 || physical.height - logical.height > 1 else {
            return nil
        }
        let sdk = (Bundle.main.object(forInfoDictionaryKey: "DTSDKName") as? String) ?? "未知 SDK"
        return String(
            format: "界面按 %.0f×%.0f 排版，屏幕是 %.0f×%.0f · 打包 %@",
            logical.width, logical.height, physical.width, physical.height, sdk
        )
    }

    private func infoRow(_ title: String, _ value: String,
                         color: Color = .secondary) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 14.5))
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(.system(size: 14.5))
                .foregroundStyle(color)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var dangerCard: some View {
        Button {
            confirmLogout = true
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "rectangle.portrait.and.arrow.right")
                    .font(.system(size: 14, weight: .semibold))
                Text("断开并清除密码")
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(Color.red)
            .frame(maxWidth: .infinity)
            .cardSurface(horizontal: 16, top: 13, bottom: 13)
            .cardTapShape()
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 卡片容器

struct SectionCard<Content: View, Accessory: View>: View {
    let title: String
    let icon: String
    /// 标题行右侧的「小挂件」：状态胶囊、开关之类。
    ///
    /// **v3.1.9：这里原来是 `AnyView?`，别再改回去。**
    /// `AnyView` 会把视图的静态类型抹掉，SwiftUI 因此没法比较「这一次和上一次是不是同一个
    /// 东西」，只能每次父视图刷新就把整棵子树拆掉重建。代理页的数据每 2 秒回来一批，
    /// 「控制面板」那张卡（`ProxyPanelCard`）以前就是这个写法，于是卡里那颗整宽按钮
    /// 每 2 秒被重新建一次——用户看到的就是按钮自己在闪（2026-11-17 17:09 反馈）。
    ///
    /// 换成泛型参数后视图身份稳定：值没变，SwiftUI 连 body 都不会重新算。
    /// 不传挂件的调用点由下面 `where Accessory == EmptyView` 的重载兜住，调用处一个字不用改。
    let accessory: Accessory
    let content: Content

    init(_ title: String, icon: String,
         @ViewBuilder content: () -> Content) where Accessory == EmptyView {
        self.title = title
        self.icon = icon
        self.accessory = EmptyView()
        self.content = content()
    }

    init(_ title: String, icon: String,
         @ViewBuilder accessory: () -> Accessory,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        // v3.3.1：卡头恢复图标 + 16 半粗主色字（用户 2026-11-19 指出 v3.3.0
        // 把标题压成灰字、图标全丢了）。`icon` 形参本来就在，这里重新渲染出来；
        // 标题走共用的 `CardTitle`，和概览 / 网络 / 代理完全同一套。
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                CardTitle(title: title, icon: icon)
                Spacer(minLength: 8)
                accessory
            }
            .padding(.bottom, 8)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }
}

// MARK: - 网页后台选择弹窗

/// 网页后台双入口选择浮层（v3.6.8 重设计）：
/// 仅压暗背景不糊全屏（遵循 v3.2.6 规范），主卡采用磨砂玻璃 + 双色功能磁贴 + 端口胶囊 + 轻圆关闭钮 + 修改端口入口。
private struct WebPanelChoiceOverlay: View {
    @Environment(\.colorScheme) private var scheme
    let routerName: String
    let profile: RouterProfile
    @Binding var autoFillCredentials: Bool
    let onSelect: (RouterWebKind) -> Void
    let onEditPorts: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(scheme == .dark ? 0.52 : 0.28)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { onDismiss() }

            VStack(alignment: .leading, spacing: 14) {
                headerRow

                VStack(spacing: 10) {
                    choiceTile(kind: .official)
                    choiceTile(kind: .luci)
                }

                CardRule()

                autoFillRow

                CardRule()

                footerBar
            }
            .padding(20)
            .frame(maxWidth: 340, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(scheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06),
                                  lineWidth: 0.75)
            }
            .shadow(color: .black.opacity(scheme == .dark ? 0.55 : 0.16),
                    radius: 28, y: 12)
            .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .onTapGesture {}
            .padding(.horizontal, 24)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.blue.opacity(0.12))
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.blue.opacity(0.22), lineWidth: 0.8)
                RouterGlyph(size: 24, tint: .blue)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 2) {
                Text("网页后台")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("\(routerName) · \(profile.host)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color.primary.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
    }

    private func choiceTile(kind: RouterWebKind) -> some View {
        let isOfficial = kind == .official
        let tint: Color = isOfficial ? .blue : .indigo
        let icon = isOfficial ? "globe" : "wrench.and.screwdriver.fill"
        let port = isOfficial ? profile.officialPortValue : profile.webPortValue
        let subtitle = isOfficial ? "GL.iNet 图形化管理面板" : "OpenWrt 进阶系统配置"

        return Button {
            onSelect(kind)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(tint.opacity(0.14))
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(tint.opacity(0.24), lineWidth: 0.8)
                    Image(systemName: icon)
                        .font(.system(size: isOfficial ? 19 : 17.5, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(kind.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)

                        Spacer(minLength: 4)

                        Text(verbatim: "端口 \(port)")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(tint)
                            .frame(minWidth: 68)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(tint.opacity(0.12), in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                ZStack {
                    Circle()
                        .fill(tint.opacity(0.10))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 28, height: 28)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(scheme == .dark ? Color.white.opacity(0.06) : Color(.secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.05),
                                  lineWidth: 0.6)
            }
            .cardTapShape(radius: 18)
        }
        .buttonStyle(PanelChoiceTileStyle())
    }

    private var autoFillRow: some View {
        let iconTint = autoFillCredentials ? Color.blue : Color.secondary
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconTint.opacity(0.12))
                Image(systemName: "key.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(iconTint)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1.5) {
                Text("自动填充凭据")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color.primary)
                Text(autoFillCredentials ? "打开网页时自动填入当前密码" : "需在网页内手动输入密码")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Toggle("", isOn: $autoFillCredentials)
                .labelsHidden()
                .blueSwitch()
        }
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Text(verbatim: "官方 :\(profile.officialPortValue) · LuCI :\(profile.webPortValue)")
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(action: onEditPorts) {
                HStack(spacing: 2) {
                    Text("修改端口")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

private struct PanelChoiceTileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

// MARK: - 切换连接

/// 已保存的连接列表。
///
/// v1.28.29 换成和「新建连接」同一套系统表单弹窗：`NavigationStack` + `Form`，
/// 导航栏「关闭」在左、标题居中，列表是原生分组卡 + 缩进分隔线，没有拖动条。
/// （用户：「这三个弹出窗口都改成（新建连接）这种的弹窗」）
///
/// 切换动作从「点整行」改成「行尾开关」——一行只有一枚开关亮着，
/// 打开哪一行就切到哪台（用户：「这两个增加切换按钮」）。
/// **当前那台的开关关不掉**：关掉没有语义，`set` 里直接返回，
/// 取值来源是 `profile.id == currentProfileID`，界面会立刻弹回原样。
private struct RouterSwitcherSheet: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    /// 待删除的连接。非 nil 就浮确认卡（自绘，不用系统 confirmationDialog——
    /// 在 sheet 里弹系统对话框，iOS 26 会把它锚到页面半空）。
    @State private var pendingDelete: RouterProfile?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if model.profiles.isEmpty {
                        emptyState
                            .adaptiveRowBackground()
                    } else {
                        ForEach(model.profiles) { profile in
                            row(profile)
                                // v2.4.10：行底逐行挂，挂在 Form 上不传递。
                                .adaptiveRowBackground()
                        }
                    }
                } header: {
                    Text(caption)
                } footer: {
                    Text("打开开关即切换，面板会收起并开始连接；删除会一并清掉钥匙串里存的密码。")
                }
            }
            .themedFormBackground()
            .navigationTitle("切换连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .navBarTint()
                }
            }
        }
        .overlay { deleteConfirm }
    }

    private var caption: String {
        model.profiles.isEmpty ? "还没有保存过连接" : "共 \(model.profiles.count) 个"
    }

    /// 空状态：白卡里居中的图标 + 两行字，不用单独的组件——
    /// 以前那套 `SheetEmptyState` 自带一张白卡，套进 Form 的行里会双层嵌套。
    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "router")
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)
            Text("还没有保存过连接")
                .font(.system(size: 15, weight: .medium))
            Text("回到设置页点「新建连接」，填好路由器地址和密码即可")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private func row(_ profile: RouterProfile) -> some View {
        let isCurrent = profile.id == model.currentProfileID
        let isConnecting = model.connecting
            && model.attemptTarget?.profile.id == profile.id

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isCurrent ? Color.blue.opacity(0.16) : Color(.tertiarySystemFill))
                    .frame(width: 34, height: 34)
                // 线稿图标没有实心版，靠颜色区分：当前那台给主色，其余降到次要灰。
                RouterGlyph(size: 22, tint: isCurrent ? Color.blue : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.connectionName(for: profile))
                        .font(UI.row(isCurrent ? .semibold : .regular))
                        .lineLimit(1)
                    if isCurrent {
                        Text("当前")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                Text(profile.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if isConnecting {
                ProgressView().controlSize(.mini)
            }

            Button {
                pendingDelete = profile
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.red.opacity(0.85))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            // Form 的行里必须 borderless：不指定样式的话，点这一枚会把整行当按钮。
            .buttonStyle(.borderless)
            .accessibilityLabel("删除 \(model.connectionName(for: profile))")

            Toggle("", isOn: switchBinding(for: profile))
                .labelsHidden()
                .blueSwitch()
                .accessibilityLabel("切换到 \(model.connectionName(for: profile))")
        }
        .padding(.vertical, 4)
    }

    /// 开关的取值只有一个来源：是不是当前连接。
    ///
    /// 不另存一份状态——切换成功后 `currentProfileID` 一变，这一列开关自己就跟着挪。
    /// 关掉（`on == false`）一律忽略：当前那台关掉没有语义，
    /// 别的本来也没亮，弹回去就是最直白的反馈。
    private func switchBinding(for profile: RouterProfile) -> Binding<Bool> {
        Binding {
            profile.id == model.currentProfileID
        } set: { on in
            guard on, profile.id != model.currentProfileID, !model.connecting else { return }
            // 先收起面板，让连接弹窗能盖在最上面。
            dismiss()
            Task { await model.switchTo(profile) }
        }
    }

    /// 删除确认：一层遮罩 + 一张卡片，点遮罩取消。
    @ViewBuilder
    private var deleteConfirm: some View {
        if let profile = pendingDelete {
            SheetOverlay(onDismiss: { pendingDelete = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("删除「\(model.connectionName(for: profile))」？")
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(2)
                        Text(profile.id == model.currentProfileID
                             ? "这是当前正在使用的连接，删除后会立即断开，需要重新填写密码。"
                             : "密码会一起从钥匙串里删除，重新添加时要再输一次。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingDelete = nil }
                        SheetOverlayButton(title: "删除连接", tint: .red) {
                            model.deleteProfile(profile)
                            pendingDelete = nil
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 连接编辑

/// 编辑器要打开哪一种：新建，还是编辑某一个已保存的连接。
///
/// 之前用 `showEditor` 布尔 + 单独的 `editProfile` 两个状态驱动 `.sheet(isPresented:)`，
/// 点「编辑」时 sheet 的内容闭包可能拿到还没写入的旧值（nil），于是第一次点开
/// 总是「新建连接」。改成用 item 驱动，数据本身决定弹窗，就不会再错位。
/// 送去裁切页的一次任务。
///
/// 用 `item:` 而不是 `isPresented:`：换一张图要换一个 `id`，`fullScreenCover`
/// 才会把裁切页整套重建（缩放、偏移回到初始），而不是复用一个停在上次的视图。
/// 背景卡的全屏路由（v2.4.17 只剩一种：进裁切页）。
///
/// 挑新图改回系统 `PhotosPicker` 之后，挑图这一段由系统在独立进程里托管，
/// 不需要（也没法）塞进 `fullScreenCover` —— 那个 cover 现在就只干一件事：
/// 把裁切页整屏盖上来。
private enum BackgroundRoute: Identifiable {
    /// `isAddingNew == true` 表示从相册挑了新图准备加入壁纸库；`false` 表示原地调整当前壁纸。
    case adjust(UUID, UIImage, Bool)

    var id: String {
        switch self {
        case .adjust(let token, _, _): return "adjust-" + token.uuidString
        }
    }
}

/// 外观卡（v3.6.7 将浅/深主题切换与原 `BackgroundCard` 合并；背景部分自 v2.4.11 起独立于 `SettingsView`）。
///
/// **为什么必须独立成子视图**：这一块要弹系统相册，而 `SettingsView` 的本体会因为 `model`
/// 的任何变化重新求值（连接状态、重连、轮询回来的数据都算）。弹窗宿主视图被重建
/// 一次，系统就可能把选择器再呈现一遍——用户翻相册翻到一半，弹窗自己刷回顶部
/// （v2.4.11 的第一条反馈就是这么坏的）。
///
/// 拆成一个**不带任何入参**的视图之后，父级重算时它的存储属性一个都没变，
/// SwiftUI 会跳过它的 `body`，弹窗的生命周期只由下面这几个 `@State` 决定。
/// 注意这里刻意不读 `model` 的任何属性（只在闭包里调方法），否则等于又把
/// `model` 的变化接回了 body。
private struct AppearanceCard: View {
    @Environment(AppModel.self) private var model
    // v1.28.26：默认值从 "system" 改成 "light"——「跟随系统」这个选项已经删了，
    // 新装用户不该落在一个界面上不存在的状态上。老用户的 "system" 由 RootView 迁移。
    @AppStorage("themeMode") private var themeMode = "light"
    @State private var store = BackgroundImageStore.shared
    /// 当前盖在设置页上的那个全屏路由（v2.4.12）。
    ///
    /// 只用**一个** `fullScreenCover` 承载两种去处：挑新图 / 调整已有图。
    /// 同一个视图上叠两个 cover，系统只保证了「不要同时弹」，先弹哪个、关掉之后
    /// 另一个还认不认，都不在契约里——一个路由枚举最稳。
    @State private var route: BackgroundRoute?
    /// 相片读不出来时给一句人话，不然点完像没反应。
    @State private var pickError: String?
    /// 系统照片选择器（v2.4.17 起挑图就走它）。
    ///
    /// **为什么回到原生**：「已隐藏」相簿 iOS 16 起默认有 Face ID 锁，锁着时 PhotoKit
    /// 对第三方一律不下发隐藏资产（`includeHiddenAssets`、`smartAlbumAllHidden` 都没用，
    /// v2.4.13～v2.4.16 四个版本撞的就是这堵墙）。Apple 留的唯一通道就是 `PhotosPicker`：
    /// 用户在系统界面里亲手挑，系统才把图交出来。自建网格做不到这件事，索性整条路让回去。
    @State private var pickerPresented = false
    @State private var pickerItems: [PhotosPickerItem] = []
    /// 正在把选中的原图读出来（iCloud 照片或批量导入时显示进度）。
    @State private var readingPick = false
    @State private var readingStatusText = "正在读取原图…"
    @State private var confirmClearWallpapers = false

    private struct ThemeOption: Identifiable {
        let id: String
        let title: String
        let icon: String
    }

    private var themeOptions: [ThemeOption] {
        [ThemeOption(id: "light", title: "浅色", icon: "sun.max.fill"),
         ThemeOption(id: "dark", title: "深色", icon: "moon.fill")]
    }

    /// 系统选择器或裁切页任意一个还盖在屏幕上，就算「有系统浮层」。
    /// 报给 `AppModel` 后，这期间回前台不会触发重连——重连会把根视图整套换掉，
    /// 选择器被顺手关掉，同样是「翻到一半被打断」。
    private var modalBusy: Bool { route != nil || pickerPresented || readingPick }

    var body: some View {
        SectionCard("外观", icon: "circle.lefthalf.filled") {
            VStack(spacing: 12) {
                themeRow
                CardRule()
                if store.isOn {
                    enabledBackgroundPanel
                    opacityRow
                } else {
                    compactBackgroundRow
                }
                if readingPick {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(readingStatusText)
                            .font(.system(size: 11))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let pickError {
                    Text(pickError)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onChange(of: modalBusy) { _, busy in model.setModalActive(busy) }
        .onAppear {
            model.setModalActive(modalBusy)
        }
        .onDisappear { model.setModalActive(false) }
        // v2.4.17：挑图交给系统选择器；v4.1.6 支持一次多选最多 20 张。
        .photosPicker(isPresented: $pickerPresented,
                      selection: $pickerItems,
                      maxSelectionCount: 20,
                      matching: .images,
                      preferredItemEncoding: .current)
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            handlePickerItems(items)
        }
        .fullScreenCover(item: $route) { route in
            switch route {
            case .adjust(_, let image, let isAddingNew):
                BackgroundCropView(image: image,
                                   onCancel: { self.route = nil },
                                   onUse: { cropped in
                                       if isAddingNew {
                                           store.add(cropped: cropped, original: image, activate: true)
                                       } else {
                                           store.replaceCurrent(cropped: cropped, original: image)
                                       }
                                       self.route = nil
                                   })
            }
        }
        .confirmationDialog("清空全部壁纸？",
                            isPresented: $confirmClearWallpapers,
                            titleVisibility: .visible) {
            Button("清空全部 \(store.wallpaperIDs.count) 张壁纸", role: .destructive) {
                store.removeAll()
                pickError = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除壁纸库中的全部壁纸并关闭自定义背景。")
        }
    }

    private var themeRow: some View {
        HStack(spacing: 4) {
            ForEach(themeOptions) { option in
                let selected = themeMode == option.id
                Button {
                    if store.autoTheme {
                        store.setAutoTheme(false)
                    }
                    themeMode = option.id
                } label: {
                    Label(option.title, systemImage: option.icon)
                        .font(.system(size: 14, weight: selected ? .semibold : .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background {
                            Capsule()
                                .fill(selected ? Color.blue.opacity(0.16) : Color.clear)
                                .overlay {
                                    Capsule()
                                        .strokeBorder(selected ? Color.blue.opacity(0.28) : Color.clear, lineWidth: 0.6)
                                }
                        }
                        .foregroundStyle(selected ? Color.blue : Color.secondary)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color(uiColor: .secondarySystemFill), in: Capsule())
    }

    private var compactBackgroundRow: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                Image(systemName: "photo")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 2) {
                Text("自定义背景")
                    .font(.system(size: 15, weight: .medium))
                Text("支持多选壁纸，每次打开随机切换")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                startPicking()
            } label: {
                Text("选择图片")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.blue)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.blue.opacity(0.14), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var enabledBackgroundPanel: some View {
        HStack(alignment: .center, spacing: 12) {
            NavigationLink {
                WallpaperManagerView()
            } label: {
                currentThumbnailPreview
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("自定义背景")
                        .font(.system(size: 15, weight: .semibold))
                    Text(store.hasMultipleWallpapers
                         ? "共 \(store.wallpaperIDs.count) 张 · \(store.randomOnLaunch ? "每次打开随机切换" : "已固定当前壁纸")"
                         : "壁纸已铺满 · 卡片透明度 \(Int((store.opacity * 100).rounded()))%")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                HStack(spacing: 6) {
                    NavigationLink {
                        WallpaperManagerView()
                    } label: {
                        actionLabel("壁纸库", icon: "photo.on.rectangle",
                                    tint: .blue, fill: Color.blue.opacity(0.14))
                    }
                    .buttonStyle(.plain)

                    Button {
                        openAdjuster()
                    } label: {
                        actionLabel("调整", icon: "crop",
                                    tint: .blue, fill: Color.blue.opacity(0.14))
                    }
                    .buttonStyle(.plain)

                    Button {
                        if store.hasMultipleWallpapers {
                            confirmClearWallpapers = true
                        } else {
                            store.removeAll()
                            pickError = nil
                        }
                    } label: {
                        actionLabel("移除", icon: "trash",
                                    tint: .secondary,
                                    fill: Color(uiColor: .secondarySystemFill))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var currentThumbnailPreview: some View {
        if let thumb = store.thumbnail {
            let aspect = thumb.size.height > 0 ? (thumb.size.width / thumb.size.height) : 0.46
            let rawWidth = (84.0 * aspect).rounded()
            let previewWidth = min(64, max(28, rawWidth))
            let previewHeight = aspect > 0 ? min(84, (previewWidth / aspect).rounded()) : 84
            Image(uiImage: thumb)
                .resizable()
                .scaledToFill()
                .frame(width: previewWidth, height: previewHeight)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.8)
                }
                .shadow(color: Color.black.opacity(0.16), radius: 4, y: 1)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                Image(systemName: "photo")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .frame(width: 42, height: 76)
        }
    }

    /// 滑块调的是**卡片 / 瓦片 / 行底的透明度**，不是壁纸（v2.4.7 用户明确）。
    /// 0% = 卡片全实心，100% = 卡片填充为 0、只剩轮廓，壁纸始终是原图。
    private var opacityRow: some View {
        HStack(spacing: 10) {
            Text("卡片透明度")
                .font(.system(size: 14))
                .fixedSize()
            OpacitySlider(value: Binding(get: { store.opacity },
                                         set: { store.setOpacity($0) }))
            Text("\(Int((store.opacity * 100).rounded()))%")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }

    /// 三个小动作按钮的统一外观：图标 + 两字标题，等宽。
    private func actionLabel(_ title: String,
                             icon: String,
                             tint: Color,
                             fill: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(fill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .foregroundStyle(tint)
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - 挑新图（系统选择器）

    private func startPicking() {
        pickError = nil
        pickerPresented = true
    }

    /// 系统选择器交回来的图：
    /// - 单选 1 张：后台降采样到 3000 → 盖裁切页微调 → 加入壁纸库；
    /// - 多选多张：后台逐张降采样并按当前屏幕比例居中铺满裁切 → 批量加入壁纸库（每张仍可随时点「调整」微调）。
    private func handlePickerItems(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        pickError = nil
        readingPick = true
        let total = items.count
        readingStatusText = total == 1 ? "正在读取原图…" : "正在导入 1/\(total)…"

        Task { @MainActor in
            pickerItems = []

            if total == 1, let first = items.first {
                let data = try? await first.loadTransferable(type: Data.self)
                guard let data else {
                    readingPick = false
                    pickError = "这张照片读不出来，换一张试试（iCloud 原图需要先下载）"
                    return
                }
                let ready = await Task.detached(priority: .userInitiated) {
                    BackgroundCropper.downsample(data: data, maxSide: 3000)
                }.value
                guard let ready else {
                    readingPick = false
                    pickError = "这张照片读不出来，换一张试试（iCloud 原图需要先下载）"
                    return
                }
                readingPick = false
                try? await Task.sleep(nanoseconds: 200_000_000)
                route = .adjust(UUID(), ready, true)
                return
            }

            let screenSize = UIScreen.main.bounds.size
            var importedCount = 0
            var failedCount = 0
            for (index, item) in items.enumerated() {
                readingStatusText = "正在导入 \(index + 1)/\(total)…"
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    failedCount += 1
                    continue
                }
                let result: (UIImage, UIImage)? = await Task.detached(priority: .userInitiated) {
                    guard let original = BackgroundCropper.downsample(data: data, maxSide: 3000) else {
                        return nil
                    }
                    let cropped = BackgroundCropper.centerFillCrop(original, viewport: screenSize)
                    return (cropped, original)
                }.value
                if let (cropped, original) = result {
                    store.add(cropped: cropped, original: original, activate: importedCount == 0)
                    importedCount += 1
                } else {
                    failedCount += 1
                }
            }
            readingPick = false
            if importedCount == 0 {
                pickError = "选中的照片都读不出来，请确认 iCloud 原图已下载"
            } else if failedCount > 0 {
                pickError = "已导入 \(importedCount) 张壁纸，另有 \(failedCount) 张读取失败"
            }
        }
    }

    // MARK: - 调整已有背景

    private func openAdjuster() {
        guard let source = store.original ?? store.image else { return }
        route = .adjust(UUID(), source, false)
    }
}

/// 独立壁纸库管理页（3 列竖屏网格）：支持几十张壁纸流畅浏览、点选切换、单张删除、继续多选添加、
/// 一键随机换与清空二次确认，不再把缩略图挤在设置首页的外观卡里。
private struct WallpaperManagerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var store = BackgroundImageStore.shared
    @State private var pickerPresented = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var route: BackgroundRoute?
    @State private var readingPick = false
    @State private var readingStatusText = "正在读取原图…"
    @State private var confirmClearWallpapers = false
    @State private var pickError: String?
    @State private var confirmClearAll = false

    private var modalBusy: Bool { route != nil || pickerPresented || readingPick }

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                summaryCard

                if readingPick {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.mini)
                        Text(readingStatusText)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .cardSurface(horizontal: 14, top: 10, bottom: 10)
                }

                if let pickError {
                    Text(pickError)
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .cardSurface(horizontal: 14, top: 10, bottom: 10)
                }

                if store.wallpaperIDs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text("还没有添加壁纸")
                            .font(.system(size: 15, weight: .semibold))
                        Text("点击右上角 + 可一次多选多张照片，每次打开 App 随机使用一张。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                    .cardSurface()
                } else {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(store.wallpaperIDs, id: \.self) { id in
                            wallpaperCell(id: id)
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
        .navigationTitle("壁纸库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.visible, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    pickError = nil
                    pickerPresented = true
                } label: {
                    Image(systemName: "plus")
                }
                .navBarTint()
                .accessibilityLabel("添加壁纸")
            }
            if !store.wallpaperIDs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if store.hasMultipleWallpapers {
                            Button {
                                store.rotateRandomlyAsync(manual: true)
                            } label: {
                                Label("随机换一张", systemImage: "shuffle")
                            }
                            Button {
                                store.setRandomOnLaunch(!store.randomOnLaunch)
                            } label: {
                                Label(store.randomOnLaunch ? "切换为固定模式" : "切换为随机模式",
                                      systemImage: store.randomOnLaunch ? "pin" : "shuffle")
                            }
                        }
                        Button(role: .destructive) {
                            confirmClearAll = true
                        } label: {
                            Label("清空全部壁纸", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .navBarTint()
                }
            }
        }
        .onAppear {
            model.pushSecondarySuspend()
            model.setModalActive(modalBusy)
            store.loadThumbnailsIfNeeded()
        }
        .onChange(of: modalBusy) { _, busy in model.setModalActive(busy) }
        .onChange(of: store.wallpaperIDs) { _, ids in
            store.loadThumbnailsIfNeeded()
            if ids.isEmpty {
                dismiss()
            }
        }
        .onDisappear {
            model.setModalActive(false)
            model.popSecondarySuspend()
        }
        .photosPicker(isPresented: $pickerPresented,
                      selection: $pickerItems,
                      maxSelectionCount: 20,
                      matching: .images,
                      preferredItemEncoding: .current)
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            handlePickerItems(items)
        }
        .fullScreenCover(item: $route) { route in
            switch route {
            case .adjust(_, let image, let isAddingNew):
                BackgroundCropView(image: image,
                                   onCancel: { self.route = nil },
                                   onUse: { cropped in
                                       if isAddingNew {
                                           store.add(cropped: cropped, original: image, activate: true)
                                       } else {
                                           store.replaceCurrent(cropped: cropped, original: image)
                                       }
                                       self.route = nil
                                   })
            }
        }
        .overlay {
            if confirmClearAll {
                SheetOverlay(onDismiss: { confirmClearAll = false }) {
                    SheetOverlayCard {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("清空全部壁纸？")
                                .font(.system(size: 17, weight: .semibold))
                            Text("将移除壁纸库中的全部 \(store.wallpaperIDs.count) 张壁纸并关闭自定义背景。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack(spacing: 10) {
                            SheetOverlayButton(title: "取消") {
                                confirmClearAll = false
                            }
                            SheetOverlayButton(title: "全部清空", tint: .red) {
                                confirmClearAll = false
                                store.removeAll()
                            }
                        }
                    }
                }
            }
        }
    }

    private var summaryCard: some View {
        let detected = store.activeWallpaperID.flatMap { store.themeModes[$0] }
        let autoThemeSub: String = {
            if !store.autoTheme { return "开启后按当前壁纸明暗自动切换浅色/深色" }
            if detected == "light" { return "当前壁纸偏亮，已自动使用浅色主题" }
            if detected == "dark" { return "当前壁纸偏暗，已自动使用深色主题" }
            return "按当前壁纸明暗自动切换浅色/深色"
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("共 \(store.wallpaperIDs.count) 张壁纸")
                        .font(.system(size: 15, weight: .semibold))
                        .monospacedDigit()
                    Text(store.hasMultipleWallpapers
                         ? (store.randomOnLaunch
                            ? "随机模式：每次打开随机切换（洗牌防重）"
                            : "固定模式：始终使用当前选中的壁纸")
                         : "点击右上角 + 可一次多选添加更多壁纸")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                if store.hasMultipleWallpapers {
                    Button {
                        store.rotateRandomlyAsync(manual: true)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 11, weight: .semibold))
                            Text("随机换")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if store.hasMultipleWallpapers {
                CardRule()
                HStack(spacing: 10) {
                    Text("壁纸模式")
                        .font(.system(size: 14))
                    Spacer(minLength: 6)
                    HStack(spacing: 3) {
                        modePill("随机", icon: "shuffle", selected: store.randomOnLaunch) {
                            store.setRandomOnLaunch(true)
                        }
                        modePill("固定", icon: "pin.fill", selected: !store.randomOnLaunch) {
                            store.setRandomOnLaunch(false)
                        }
                    }
                    .padding(3)
                    .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                }
            }

            CardRule()

            Toggle(isOn: Binding(
                get: { store.autoTheme },
                set: { store.setAutoTheme($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("随壁纸自动切换主题")
                        .font(.system(size: 14))
                    Text(autoThemeSub)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .blueSwitch()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func modePill(_ title: String, icon: String, selected: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? Color.blue : Color.secondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background {
                if selected {
                    Capsule()
                        .fill(Color.blue.opacity(0.16))
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.blue.opacity(0.28), lineWidth: 0.6)
                        }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var screenAspectRatio: CGFloat {
        let size = UIScreen.main.bounds.size
        guard size.width > 0, size.height > 0 else { return 9.0 / 19.5 }
        return min(size.width, size.height) / max(size.width, size.height)
    }

    private func wallpaperCell(id: String) -> some View {
        let isActive = store.activeWallpaperID == id
        let mode = store.themeModes[id]

        return ZStack(alignment: .topTrailing) {
            Color.clear
                .aspectRatio(screenAspectRatio, contentMode: .fit)
                .overlay {
                    if let thumb = store.thumbnails[id] {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(Color(uiColor: .secondarySystemFill))
                            .overlay {
                                ProgressView().controlSize(.mini)
                            }
                    }
                }
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 4) {
                        if isActive {
                            Text("当前")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue, in: Capsule())
                        }
                        if let mode {
                            Image(systemName: mode == "light" ? "sun.max.fill" : "moon.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(mode == "light" ? Color.yellow : Color.white)
                                .frame(width: 20, height: 20)
                                .background(Color.black.opacity(0.48), in: Circle())
                        }
                    }
                    .padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isActive ? Color.blue : Color.primary.opacity(0.16),
                            lineWidth: isActive ? 2.2 : 0.7
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture {
                    store.select(id: id)
                }
                .contextMenu {
                    if !isActive {
                        Button {
                            store.select(id: id)
                        } label: {
                            Label("设为当前壁纸", systemImage: "checkmark.circle")
                        }
                    }
                    Button {
                        if !isActive { store.select(id: id) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            if let src = store.original ?? store.image {
                                route = .adjust(UUID(), src, false)
                            }
                        }
                    } label: {
                        Label("调整裁切", systemImage: "crop")
                    }
                    Divider()
                    Button(role: .destructive) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            store.remove(id: id)
                        }
                    } label: {
                        Label("删除此壁纸", systemImage: "trash")
                    }
                }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    store.remove(id: id)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 21, height: 21)
                    .background(Color.black.opacity(0.58), in: Circle())
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除此壁纸")
        }
    }

    private func handlePickerItems(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        pickError = nil
        readingPick = true
        let total = items.count
        readingStatusText = total == 1 ? "正在读取原图…" : "正在导入 1/\(total)…"

        Task { @MainActor in
            pickerItems = []

            if total == 1, let first = items.first {
                let data = try? await first.loadTransferable(type: Data.self)
                guard let data else {
                    readingPick = false
                    pickError = "这张照片读不出来，换一张试试（iCloud 原图需要先下载）"
                    return
                }
                let ready = await Task.detached(priority: .userInitiated) {
                    BackgroundCropper.downsample(data: data, maxSide: 3000)
                }.value
                guard let ready else {
                    readingPick = false
                    pickError = "这张照片读不出来，换一张试试（iCloud 原图需要先下载）"
                    return
                }
                readingPick = false
                try? await Task.sleep(nanoseconds: 200_000_000)
                route = .adjust(UUID(), ready, true)
                return
            }

            let screenSize = UIScreen.main.bounds.size
            var importedCount = 0
            var failedCount = 0
            for (index, item) in items.enumerated() {
                readingStatusText = "正在导入 \(index + 1)/\(total)…"
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    failedCount += 1
                    continue
                }
                let result: (UIImage, UIImage)? = await Task.detached(priority: .userInitiated) {
                    guard let original = BackgroundCropper.downsample(data: data, maxSide: 3000) else {
                        return nil
                    }
                    let cropped = BackgroundCropper.centerFillCrop(original, viewport: screenSize)
                    return (cropped, original)
                }.value
                if let (cropped, original) = result {
                    store.add(cropped: cropped, original: original, activate: importedCount == 0)
                    importedCount += 1
                } else {
                    failedCount += 1
                }
            }
            readingPick = false
            if importedCount == 0 {
                pickError = "选中的照片都读不出来，请确认 iCloud 原图已下载"
            } else if failedCount > 0 {
                pickError = "已导入 \(importedCount) 张壁纸，另有 \(failedCount) 张读取失败"
            }
        }
    }
}

/// 自定义不透明度滑块（v2.4.5）。
///
/// 系统 `Slider` 的填充色是按拇指**中心**算的，可轨道本身却画到视图边缘；
/// 拉到 100% 时，拇指右边缘到轨道右端还差半个拇指宽，那一小截被填成蓝色，
/// 白色拇指盖不住，就露出一颗蓝色小尾巴；拉到 0% 时左边同理，是一条蓝色
/// 直角断头。用户截的两张图里两端都是这个毛病。
///
/// 自己画一遍就能把两端收干净：灰色底轨整条铺满，蓝色只画到拇指中心，
/// 拇指圆心严格限制在 `[半径, 宽度 - 半径]`，两端蓝条完全藏在拇指底下。
/// 轨道用 Capsule，两端天然是圆角，也不会再有方角。
private struct OpacitySlider: View {
    @Binding var value: Double

    private enum DragLock {
        case undecided
        case horizontal
        case rejected
    }

    @State private var dragLock: DragLock = .undecided

    private let trackHeight: CGFloat = 6
    private let thumbSize: CGFloat = 22

    var body: some View {
        GeometryReader { geo in
            let radius = thumbSize / 2
            let usable = max(geo.size.width - thumbSize, 1)
            let centerX = radius + CGFloat(min(max(value, 0), 1)) * usable
            let dragging = dragLock == .horizontal

            ZStack(alignment: .leading) {
                // 底轨：0% 时也能看到一条完整、圆角的浅灰槽。
                Capsule()
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .frame(height: trackHeight)
                // 已填充段：只到拇指中心，两端都不会探出拇指。
                Capsule()
                    .fill(Color.blue)
                    .frame(width: max(centerX, trackHeight), height: trackHeight)
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.18), radius: dragging ? 3 : 2, y: 1)
                    .frame(width: thumbSize, height: thumbSize)
                    .scaleEffect(dragging ? 1.12 : 1.0)
                    .animation(.easeOut(duration: 0.14), value: dragging)
                    .offset(x: centerX - radius)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            // v4.2.3：使用 simultaneousGesture + 横向意图锁，避免上下滚动设置页或轻碰轨道时误触改透明度。
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { g in
                        if dragLock == .undecided {
                            let dx = abs(g.translation.width)
                            let dy = abs(g.translation.height)
                            if dy > dx {
                                dragLock = .rejected
                                return
                            }
                            if dx >= 8 && dx > dy * 1.4 {
                                dragLock = .horizontal
                            } else {
                                return
                            }
                        }
                        guard dragLock == .horizontal else { return }
                        let raw = Double((g.location.x - radius) / usable)
                        value = min(max(raw, 0), 1)
                    }
                    .onEnded { _ in
                        dragLock = .undecided
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("透明度")
            .accessibilityValue("\(Int((value * 100).rounded()))%")
            // `accessibilityAdjustableAction` 自己会把元素标成 adjustable；
            // 别再写 `.accessibilityAddTraits(.adjustable)`——SwiftUI 的
            // `AccessibilityTraits` 没有这个成员（2.4.5 首次构建就折在这儿）。
            .accessibilityAdjustableAction { direction in
                if direction == .increment { value = min(value + 0.05, 1) }
                else { value = max(value - 0.05, 0) }
            }
        }
        .frame(height: 30)
    }
}

private enum ConnectionEditorRoute: Identifiable {
    case new
    case edit(RouterProfile)

    var id: String {
        switch self {
        case .new: return "new"
        case .edit(let profile): return profile.id.uuidString
        }
    }

    var profile: RouterProfile? {
        switch self {
        case .new: return nil
        case .edit(let profile): return profile
        }
    }
}

private struct ConnectionEditorView: View {
    let profile: RouterProfile?
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var label: String
    @State private var host: String
    @State private var port: String
    @State private var officialPort: String
    @State private var luciPort: String
    @State private var user: String
    @State private var password: String

    init(profile: RouterProfile?) {
        self.profile = profile
        _label = State(initialValue: profile?.label ?? "")
        _host = State(initialValue: profile?.host ?? "")
        _port = State(initialValue: String(profile?.port ?? 22))
        if let profile {
            if profile.portsExplicit == true {
                _officialPort = State(initialValue: profile.configuredOfficialPort.map(String.init) ?? "")
                _luciPort = State(initialValue: profile.configuredLuciPort.map(String.init) ?? "")
            } else {
                _officialPort = State(initialValue: String(profile.officialPortValue))
                _luciPort = State(initialValue: String(profile.webPortValue))
            }
        } else {
            _officialPort = State(initialValue: "80")
            _luciPort = State(initialValue: "8080")
        }
        _user = State(initialValue: profile?.user ?? "root")
        _password = State(initialValue: profile.flatMap {
            KeychainStore.loadPassword(account: KeychainStore.passwordAccount(for: $0))
        } ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("连接名称（可选）", text: $label)
                        .adaptiveRowBackground()
                    TextField("路由器地址", text: $host)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .adaptiveRowBackground()
                    TextField("SSH 端口", text: $port)
                        .keyboardType(.numberPad)
                        .adaptiveRowBackground()
                    // v3.8.2：两个网页后台端口允许只填一项或留空；
                    // 仅填一项时，设置页按钮直接打开该后台，不再弹窗二选一。
                    LabeledContent("官方后台端口") {
                        TextField("80（可留空）", text: $officialPort)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 130)
                    }
                    .adaptiveRowBackground()
                    LabeledContent("LuCI 后台端口") {
                        TextField("8080（可留空）", text: $luciPort)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 130)
                    }
                    .adaptiveRowBackground()
                    TextField("用户名", text: $user)
                        .textInputAutocapitalization(.never)
                        .adaptiveRowBackground()
                    SecureField("密码", text: $password)
                        .adaptiveRowBackground()
                } header: {
                    Text("连接信息")
                } footer: {
                    Text("官方端口与 LuCI 端口可只填一项或留空；只填一项时，点「打开网页后台」会直接跳转，不再弹出选择窗。")
                }

                Section {
                    Button {
                        Task {
                            let sshPort = min(max(Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22, 1), 65535)
                            let official = parseOptionalPort(officialPort)
                            let luci = parseOptionalPort(luciPort)
                            if let profile {
                                await model.updateProfile(
                                    profile,
                                    host: host,
                                    port: sshPort,
                                    user: user,
                                    password: password,
                                    label: label,
                                    webPort: luci,
                                    officialPort: official
                                )
                            } else {
                                await model.saveNewProfile(
                                    host: host,
                                    port: sshPort,
                                    user: user,
                                    password: password,
                                    label: label,
                                    webPort: luci,
                                    officialPort: official
                                )
                            }
                            // 连上了就收起表单；失败则留在这里让用户改地址，
                            // 上一台连接已经自动恢复，关掉也不会掉线。
                            if model.connected && !model.lastConnectFailed { dismiss() }
                        }
                    } label: {
                        HStack {
                            if model.connecting { ProgressView() }
                            Text(model.connecting ? "正在连接…" : "连接并保存")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(model.connecting || host.isEmpty || password.isEmpty)
                    .adaptiveRowBackground()
                }

                if let error = model.errorMessage {
                    Section {
                        ErrorBanner(text: error) { model.clearError() }
                            .clearRowBackground()
                    }
                }
            }
            .themedFormBackground()
            .navigationTitle(profile == nil ? "新建连接" : "编辑连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .navBarTint()
                }
            }
        }
    }

    private func parseOptionalPort(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Int(trimmed) else { return nil }
        return min(max(value, 1), 65535)
    }
}
