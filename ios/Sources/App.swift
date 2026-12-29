import SwiftUI
import UIKit

@main
@MainActor
struct OpenWrtMonitorApp: App {
    @State private var model = AppModel()

    init() {
        // v2.4.5：系统文本菜单（剪切 / 拷贝 / 自动填充 / 查找）的语言取的是
        // `Bundle.main.preferredLocalizations`，不是手机系统语言。Info.plist 已经
        // 用 CFBundleLocalizations 声明了中文；这里再兜一层，避免某些 iOS 版本在
        // App 没有真实 .lproj 目录时仍然回退英文。只写中文一项，因为整个 App
        // 的界面本来就全是硬编码中文，没有跟随系统语言的需求。
        UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")
        UIScrollView.appearance().showsVerticalScrollIndicator = false
        UIScrollView.appearance().showsHorizontalScrollIndicator = false
        // v4.3.8：U 盘预览 / 导出 / 缩略图缓存合计超过 500 MB 时后台删最旧的，无界面提示。
        USBCacheTrimmer.scheduleTrim()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    // v1.28.26：默认值从 "system" 改成 "light"——「跟随系统」选项已删，
    // 新装用户不该落在一个界面上根本不存在的状态上。
    @AppStorage("themeMode") private var themeMode = "light"

    // 连接弹窗：只在“发起连接”时出现，成功后自动收起，失败给重试。
    @State private var popupPhase: ConnectionPhase?
    @State private var connectStartedAt: Date?
    /// 「正在恢复连接」浮层是否已经该亮了（v3.3.8，慢 0.35 秒，避免白闪）。
    @State private var recoveringVisible = false
    @State private var recoveringTask: Task<Void, Never>?
    @State private var popupDismissTask: Task<Void, Never>?
    @State private var noticeDismissTask: Task<Void, Never>?
    /// 标记是否真正进入过后台（区分下拉通知中心的 `.inactive`），回前台时用于触发多壁纸随机切换。
    @State private var enteredBackground = false

    var body: some View {
        ZStack {
            // v2.4.4：已连接时三个根页各自在自己的视图树里挂背景层
            // （被原生 TabView / NavigationStack 的不透明容器挡住的是这一层）。
            // 这里再垫一层会叠成两遍、照片过浓，只在登录页保留底层兜底。
            if !model.connected { AppBackground() }
            Group {
                if model.connected {
                    MainTabs()
                } else {
                    LoginView()
                }
            }
            // 连接弹窗或可见的重连/操作遮罩盖着时，底下的页面才禁止点击。
            // 0.35s 重连宽限期内尚未显示浮层，不应锁死页面点击。
            .allowsHitTesting(popupPhase == nil
                              && !(model.reconnecting && recoveringVisible)
                              && model.activityTitle == nil
                              && model.proxyLogSession == nil)
            if let phase = popupPhase {
                ConnectionPopupView(
                    phase: phase,
                    routerTitle: popupTarget?.title ?? "路由器",
                    routerSubtitle: popupTarget?.subtitle ?? "",
                    startedAt: connectStartedAt,
                    onDismiss: { dismissPopup() },
                    onRetry: { retryConnect() },
                    onCancel: { cancelConnect() }
                )
                .zIndex(2)
            }
            // v3.3.8：重连浮层晚 0.35 秒才亮。回前台复用会话 / 快速重连常常在
            // 200 ms 内就结束了，旧写法会先糊一层全屏遮罩再撤掉——一次白闪，
            // 看着比实际耗时更「卡」。真慢了（超出 0.35 秒）照样亮，不会没有反馈。
            if model.proxyLogSession == nil,
               ((model.reconnecting && recoveringVisible) || model.activityTitle != nil) {
                ActivityGlassOverlay(
                    title: model.reconnecting ? "正在恢复连接" : (model.activityTitle ?? "正在处理"),
                    subtitle: model.reconnecting ? "正在重新建立 SSH 会话…" : (model.activitySubtitle ?? ""),
                    onCancel: model.reconnecting ? { model.cancelReconnect() } : nil
                )
                .transition(.opacity)
                .zIndex(2)
            }
            if let logSession = model.proxyLogSession {
                ProxyLogOverlayView(session: logSession) {
                    model.dismissProxyLog()
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(4)
            }
        }
        .overlay(alignment: .top) {
            if model.connected, let notice = model.notice {
                NoticeToast(notice: notice) {
                    noticeDismissTask?.cancel()
                    noticeDismissTask = nil
                    model.notice = nil
                }
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(3)
            }
        }
        // v3.3.7：滚动期间把刷新率顶到 120。
        // 挂在这里是为了覆盖**所有**页面——探针每 0.25s 扫一遍窗口视图树，
        // 把找到的 UIScrollView（SwiftUI 的 ScrollView / Form / List 底下都是它）
        // 登记给 `ScrollBoostCenter`。实现与原因见 `FrameRateBoost.swift`。
        .background { FrameRateBoostProbe() }
        .preferredColorScheme(colorScheme)
        .scrollIndicators(.hidden)
        .tint(.blue)
        .animation(.easeInOut(duration: 0.2), value: popupPhase)
        .animation(.easeInOut(duration: 0.2), value: model.notice)
        .onAppear { migrateThemeModeIfNeeded() }
        .onChange(of: model.connecting) { _, isConnecting in
            if isConnecting {
                popupDismissTask?.cancel()
                popupDismissTask = nil
                connectStartedAt = Date()
                popupPhase = .connecting
            } else if popupPhase?.isConnecting == true {
                // 先看「这次是否失败」：失败后上一台连接可能已经被恢复（connected 为真），
                // 那就不能按成功来演。
                if model.lastConnectFailed, let message = model.errorMessage {
                    popupPhase = .failed(message)
                } else if model.connected {
                    finishPopup()
                } else {
                    dismissPopup()
                }
            }
        }
        .onChange(of: model.connected) { _, isConnected in
            if isConnected, !model.connecting, !model.lastConnectFailed, popupPhase?.isConnecting == true {
                finishPopup()
            }
        }
        .onChange(of: model.reconnecting) { _, isRecovering in
            recoveringTask?.cancel()
            recoveringTask = nil
            guard isRecovering else {
                if recoveringVisible { recoveringVisible = false }
                return
            }
            // 0.35 秒还没好才亮浮层：快的时候用户根本不该看到这层遮罩。
            recoveringTask = Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled, model.reconnecting else { return }
                withAnimation(.easeInOut(duration: 0.15)) { recoveringVisible = true }
            }
        }
        .onChange(of: model.notice) { _, notice in
            noticeDismissTask?.cancel()
            noticeDismissTask = nil
            guard let notice else { return }
            let delayNs: UInt64 = notice.kind == .fail ? 4_500_000_000 : 3_200_000_000
            noticeDismissTask = Task {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, model.notice == notice else { return }
                model.notice = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                if enteredBackground {
                    enteredBackground = false
                    if !model.isModalActive {
                        BackgroundImageStore.shared.rotateRandomlyAsync()
                    }
                }
                Task { await model.resumeAfterForeground() }
            case .background:
                enteredBackground = true
                // 退到后台立刻停掉轮询，别让路由器替一个看不见的界面干活。
                // 先记下离开时刻：回前台要据此判断「探旧会话」还是直接重连（v3.3.8）。
                model.markBackgrounded()
                model.pausePolling()
                // v4.3.8：退后台时再按 500 MB 上限静默清一次 U 盘本地缓存（此时没有正在看的预览）。
                USBCacheTrimmer.scheduleTrim()
            default:
                break
            }
        }
    }

    /// 弹窗上要显示的「这次在连哪一台」。
    /// 失败回滚之后 currentProfile 已经退回上一台，所以优先用这次尝试的目标。
    private var popupTarget: RouterProfile? {
        model.attemptTarget?.profile ?? model.currentProfile
    }

    /// 连上了：先让弹窗停一下显示成功，再自己收起来。
    private func finishPopup() {
        popupDismissTask?.cancel()
        popupPhase = .connected
        popupDismissTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            if popupPhase?.isConnected == true {
                withAnimation { popupPhase = nil }
            }
        }
    }

    private func dismissPopup() {
        popupDismissTask?.cancel()
        popupDismissTask = nil
        withAnimation { popupPhase = nil }
        connectStartedAt = nil
    }

    /// 用户主动停止：先收弹窗再让 model 收尾，
    /// 这样 connected 回落时不会被上面的 onChange 误判成「连接成功」。
    private func cancelConnect() {
        popupDismissTask?.cancel()
        popupDismissTask = nil
        withAnimation { popupPhase = nil }
        connectStartedAt = nil
        model.cancelConnect()
    }

    private func retryConnect() {
        // 用这次尝试的目标重试。失败回滚后 currentProfile 已经变回上一台，
        // 用它重试会莫名其妙去连另一台路由器。
        guard let target = model.attemptTarget else {
            dismissPopup()
            return
        }
        popupDismissTask?.cancel()
        popupDismissTask = nil
        connectStartedAt = Date()
        popupPhase = .connecting
        Task { await model.connect(profile: target.profile, password: target.password) }
    }

    private var colorScheme: ColorScheme? {
        switch themeMode {
        case "light": return .light
        case "dark": return .dark
        // 理论上到不了这儿：默认值是 "light"，老值在 onAppear 里就被迁移成具体项了。
        // 留 nil（= 跟随系统）只是为了在迁移跑起来之前别把界面强行掰成浅色。
        default: return nil
        }
    }

    /// 「跟随系统」在 v1.28.26 被删掉了，但老用户的 UserDefaults 里还存着 "system"。
    /// 不处理的话会卡在两个坑里：`colorScheme` 返回 nil 让他们永久跟随系统（界面上根本没有这个选项），
    /// 设置页两个胶囊也都不高亮（两个都不等于 "system"）。
    ///
    /// 所以第一次进来时按**当前**系统外观落成 light / dark 并写回，之后系统换外观就不再偷偷跟着变。
    /// 用 `UITraitCollection` 而不是 `@Environment(\.colorScheme)`：这里要的是「本次启动时窗口真实的样子」，
    /// 而环境里的 colorScheme 会被上面那个 `.preferredColorScheme(colorScheme)` 影响，读到的是我们自己的设定。
    private func migrateThemeModeIfNeeded() {
        guard themeMode != "light", themeMode != "dark" else { return }
        themeMode = UITraitCollection.current.userInterfaceStyle == .dark ? "dark" : "light"
    }
}

/// 恢复连接 / 后台操作浮层：iOS 26 原生 Liquid Glass 液态玻璃弹窗。
private struct ActivityGlassOverlay: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let subtitle: String
    var onCancel: (() -> Void)? = nil

    var body: some View {
        ZStack {
            Color.black.opacity(scheme == .dark ? 0.24 : 0.08)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}

            if let onCancel {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 48, height: 48)
                        ProgressView()
                            .tint(Color.blue)
                            .controlSize(.regular)
                    }

                    VStack(spacing: 4) {
                        Text(title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                        }
                    }

                    Button(action: onCancel) {
                        Text("取消")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Capsule())
                }
                .frame(width: 248)
                .padding(.horizontal, 18)
                .padding(.vertical, 18)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.28 : 0.12), radius: 26, y: 12)
            } else {
                HStack(spacing: 12) {
                    ProgressView()
                        .tint(Color.blue)
                        .controlSize(.regular)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 13)
                .frame(minWidth: 204, maxWidth: 286, alignment: .leading)
                .glassEffect(.regular, in: Capsule())
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.28 : 0.12), radius: 22, y: 10)
            }
        }
    }
}

struct MainTabs: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var selection = 0

    var body: some View {
        // v2.1.6 起直接用系统原生底栏（iOS 26 自带液态玻璃与形变动画）。
        // 之前的自绘胶囊（AppTabBar 274x62 + TabBarGlass）整套删掉，
        // 想找回旧样子：备份在 E:/WorkBuddyJob/tmp/backup-tabbar-b87。
        // 图标走自绘路径渲染的 UIImage（TabGlyphImage）：未选中空心、选中实心，
        // 和旧自绘底栏同一套图形。b89 用 SF Symbol fill 变体被否了——那是另一套
        // 形状，不是原来的空心→填充。原生 tabItem 只认 Image，所以把旧 TabGlyph
        // 的 Path 画进 UIImage（.alwaysTemplate），颜色交给系统底栏上。
        TabView(selection: $selection) {
            OverviewView()
                .tag(0)
                .tabItem {
                    Label {
                        Text("概览")
                    } icon: {
                        Image(uiImage: TabGlyphImage.image(.overview, selected: selection == 0))
                    }
                }
            ProxyView()
                .tag(1)
                .tabItem {
                    Label {
                        Text("代理")
                    } icon: {
                        Image(uiImage: TabGlyphImage.image(.proxy, selected: selection == 1))
                    }
                }
            // v2.6.5：网络页插在代理与设置之间（用户 2026-11-15 指定）。
            // 加一项之后 `tag` 与 `AppPage(tab:)` 必须同时改，否则切页采到的还是上一页的数据。
            NetworkView()
                .tag(2)
                .tabItem {
                    Label {
                        Text("网络")
                    } icon: {
                        Image(uiImage: TabGlyphImage.image(.network, selected: selection == 2))
                    }
                }
            SettingsView()
                .tag(3)
                .tabItem {
                    Label {
                        Text("设置")
                    } icon: {
                        Image(uiImage: TabGlyphImage.image(.settings, selected: selection == 3))
                    }
                }
        }
        // 底栏选中色改走 label 色（浅色黑 / 深色白），不再跟着全局那个蓝。
        // 为什么只加在这里：`.tint` 是往下传的环境值，加在 TabView 上能精确只影响底栏；
        // 三个根页各自再写一句 `.tint(.blue)` 把页面里的控件（开关、进度条）还原成蓝，
        // 不能直接改 `RootView` 的 `.tint(.blue)`——那是同一个变量管两件事。
        .tint(.primary)
        // 采集跟着页面走：切到哪一页就只采那一页要用的数据，设置页完全不采。
        .onChange(of: selection) { _, value in
            model.setActivePage(AppPage(tab: value))
        }
        // 别的页请求跳过来（v2.8.2：概览的「连接设备」→ 网络页）。处理完立刻清空，
        // 否则下次再点同一个目标时值没变，onChange 不会触发。
        .onChange(of: model.tabRequest) { _, value in
            guard let value else { return }
            selection = value
            model.tabRequest = nil
        }
        .onAppear {
            model.setActivePage(AppPage(tab: selection))
        }
    }
}

struct LoginView: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var label = ""
    @State private var host = ""
    @State private var port = "22"
    // v3.6.3：网页后台拆成两个端口——官方（GL.iNet）后台默认 80，LuCI 默认 8080。
    @State private var officialPort = "80"
    @State private var luciPort = "8080"
    @State private var user = "root"
    @State private var password = ""
    @State private var revealPassword = false
    @State private var didAutoConnect = false
    @FocusState private var focused: Field?

    private enum Field: Hashable { case label, host, port, officialPort, luciPort, user, password }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                header

                credentialsCard
                connectButton

                if let error = model.errorMessage {
                    ErrorBanner(text: error) { model.clearError() }
                }

                Text("请确认路由器已启用 SSH，并允许局域网访问")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 20)
            .padding(.top, 46)
            .padding(.bottom, 40)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        .task {
            guard !didAutoConnect else { return }
            didAutoConnect = true
            LocalNetworkPermission.shared.request()
            if let profile = model.currentProfile {
                label = profile.label
                host = profile.host
                port = String(profile.port)
                if profile.portsExplicit == true {
                    officialPort = profile.configuredOfficialPort.map(String.init) ?? ""
                    luciPort = profile.configuredLuciPort.map(String.init) ?? ""
                } else {
                    officialPort = String(profile.officialPortValue)
                    luciPort = String(profile.webPortValue)
                }
                user = profile.user
                password = KeychainStore.loadPassword(
                    account: KeychainStore.passwordAccount(for: profile)
                ) ?? ""
            }
            await model.autoConnectIfPossible()
        }
    }

    // MARK: - 头部

    /// 图标 + 名字居中，像「登录一个服务」而不是「填一张表单」。
    private var header: some View {
        VStack(spacing: 14) {
            RouterGlyph(size: 42)
                .frame(width: 86, height: 86)
                .softTile(.blue, in: Circle())

            VStack(spacing: 5) {
                Text("OpenWrt 监控")
                    .font(.system(size: 26, weight: .bold))
                    .tracking(-0.3)
                Text("SSH 直连 · 数据仅在本机处理")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    // MARK: - 表单

    /// 一整张卡片装下全部输入项，行与行之间用缩进分隔线。
    ///
    /// 原来每个输入框头顶都挂一行「路由器地址 / SSH 端口」的小标题，
    /// 五个控件五个标题，纵向被切成五段，视线每填一格就要重新落一次。
    /// 改成「左边标签、右边输入」的一行一项后，标签列是齐的，眼睛只往下扫。
    ///
    /// 标签原来用 `subheadline` + 次要色，在白卡上又小又灰，扫视时要凑近看；
    /// 现在换成 16pt 中等粗细的正常文字色，标签是「项名」不是「提示」。
    private var credentialsCard: some View {
        VStack(spacing: 0) {
            inputRow("名称") {
                TextField("可选，例如 客厅路由器", text: $label)
                    .submitLabel(.next)
                    .focused($focused, equals: .label)
                    .onSubmit { focused = .host }
            }
            formDivider

            inputRow("路由器地址") {
                TextField("192.168.1.1", text: $host)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focused, equals: .host)
                    .onSubmit { focused = .port }
            }
            formDivider

            inputRow("SSH 端口") {
                TextField("22", text: $port)
                    .keyboardType(.numberPad)
                    .submitLabel(.next)
                    .focused($focused, equals: .port)
                    .onSubmit { focused = .officialPort }
            }
            formDivider

            // v3.6.3：网页后台拆成两行。GL 固件的 80 是官方后台、LuCI 通常在 8080；
            // v3.8.2：官方端口和 LuCI 端口允许只填一项，留空的后台将不在设置页提供入口；
            // 若只填一项，点「打开网页后台」会直接跳转，不再弹出选择浮层。
            inputRow("官方端口") {
                TextField("80（可留空）", text: $officialPort)
                    .keyboardType(.numberPad)
                    .submitLabel(.next)
                    .focused($focused, equals: .officialPort)
                    .onSubmit { focused = .luciPort }
            }
            formDivider

            inputRow("LuCI 端口") {
                TextField("8080（可留空）", text: $luciPort)
                    .keyboardType(.numberPad)
                    .submitLabel(.next)
                    .focused($focused, equals: .luciPort)
                    .onSubmit { focused = .user }
            }
            formDivider

            inputRow("用户名") {
                TextField("root", text: $user)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focused, equals: .user)
                    .onSubmit { focused = .password }
            }
            formDivider

            inputRow("密码") {
                HStack(spacing: 10) {
                    Group {
                        if revealPassword {
                            TextField("路由器 root 密码", text: $password)
                        } else {
                            SecureField("路由器 root 密码", text: $password)
                        }
                    }
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($focused, equals: .password)
                    .onSubmit { connect() }

                    Button {
                        revealPassword.toggle()
                    } label: {
                        Image(systemName: revealPassword ? "eye.slash" : "eye")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(revealPassword ? "隐藏密码" : "显示密码")
                }
            }
        }
        .adaptiveFill(Color(.secondarySystemGroupedBackground),
                      in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            AdaptiveBorder(shape: RoundedRectangle(cornerRadius: 18, style: .continuous),
                           width: 0.5, strength: 0.5)
        }
    }

    /// 一行：左边是固定宽度的标签，右边是右对齐的输入。
    ///
    /// 标签给了 88pt 的固定列宽（最长的「路由器地址」也放得下），
    /// 五个输入框的右边缘因此从同一条线起步；直接 `.fixedSize()` 的话
    /// 「名称」和「路由器地址」两种行里的输入起点会差出三四十 pt。
    private func inputRow<Content: View>(_ title: String,
                                         @ViewBuilder field: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(width: 88, alignment: .leading)
            field()
                .font(.system(size: 16))
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }

    /// 卡片里的分隔线：从标签列开始，不顶到卡片左右边。
    private var formDivider: some View {
        Rectangle()
            .fill(Color(.separator).opacity(0.55))
            .frame(height: 0.5)
            .padding(.leading, 16)
    }

    // MARK: - 动作

    private var connectButton: some View {
        Button(action: connect) {
            HStack(spacing: 8) {
                if model.connecting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
                Text(model.connecting ? "正在连接…" : "连接路由器")
                    .font(.system(size: 16, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 50)
        }
        .buttonStyle(GlassProminentButtonStyle())
        .disabled(model.connecting)
        .padding(.top, 4)
    }

    private func connect() {
        focused = nil
        LocalNetworkPermission.shared.request()
        // SSH 留空按默认 22；官方 / LuCI 端口允许留空表示不启用，只填一项时设置页直接跳转。
        let sshPort = min(max(Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22, 1), 65535)
        let official = parseOptionalPort(officialPort)
        let luci = parseOptionalPort(luciPort)
        Task {
            await model.connect(
                host: host,
                port: sshPort,
                user: user.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password,
                label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                webPort: luci,
                officialPort: official
            )
        }
    }

    private func parseOptionalPort(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Int(trimmed) else { return nil }
        return min(max(value, 1), 65535)
    }
}
