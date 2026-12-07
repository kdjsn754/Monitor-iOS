import SwiftUI
import WebKit
import Foundation

struct PanelTarget: Identifiable {
    let id = UUID()
    let url: URL
    var title: String = "控制面板"
    var autoLoginUser: String? = nil
    var autoLoginPassword: String? = nil
    /// 页面加载完成后是否自动填充并提交登录凭据；关闭时顶栏会提供手动一键填入按钮。
    var autoFillOnLoad: Bool = true
}

struct PanelView: View {
    let url: URL
    var title: String = "控制面板"
    var autoLoginUser: String? = nil
    var autoLoginPassword: String? = nil
    var autoFillOnLoad: Bool = true

    init(url: URL,
         title: String = "控制面板",
         autoLoginUser: String? = nil,
         autoLoginPassword: String? = nil,
         autoFillOnLoad: Bool = true) {
        self.url = url
        self.title = title
        self.autoLoginUser = autoLoginUser
        self.autoLoginPassword = autoLoginPassword
        self.autoFillOnLoad = autoFillOnLoad
    }

    init(target: PanelTarget) {
        self.url = target.url
        self.title = target.title
        self.autoLoginUser = target.autoLoginUser
        self.autoLoginPassword = target.autoLoginPassword
        self.autoFillOnLoad = target.autoFillOnLoad
    }
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var progress: Double = 0
    @State private var pageReady = false
    @State private var error: String?
    /// 清除网页数据的确认浮层（v2.5.5）。
    @State private var confirmClear = false
    /// v2.5.10：顶边那条亮带已经用注入样式的方式按掉了，正常这里永远是空字符串。
    /// 只有哪天它又冒出来（主题改名、规则被覆盖）才写一句「它还在、长什么样」，
    /// 贴在页面底部，截一张图就能定位。
    @State private var probe = ""

    private var canManualFillLogin: Bool {
        !autoFillOnLoad
            && !(autoLoginUser ?? "").isEmpty
            && !(autoLoginPassword ?? "").isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                PanelWebView(
                    url: url,
                    progress: $progress,
                    pageReady: $pageReady,
                    error: $error,
                    probe: $probe,
                    autoLoginUser: autoLoginUser,
                    autoLoginPassword: autoLoginPassword,
                    autoFillOnLoad: autoFillOnLoad
                )
                // v2.3.6：铺到屏幕最底。原来全屏后 WebView 只到「Home 指示条上沿」，
                // 网页自己的底栏（代理/连接/日志/规则/设置）贴着那条线，下面留一条白带。
                // 底栏是网页画的，不归 SwiftUI 管，所以只能把视口拉满、让它自己贴到底。
                .ignoresSafeArea(.container, edges: .bottom)
                if !pageReady && error == nil {
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.blue)
                        Text("正在载入\(title)…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                }
                if progress > 0 && progress < 1 {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(.blue)
                }
                if let error {
                    VStack(spacing: 10) {
                        Text("页面加载失败").font(.headline)
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("重试") {
                            NotificationCenter.default.post(name: .panelReload, object: nil)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
                }
                // v2.5.10：只有「注入的样式没生效、亮带还在」时才会有内容。平时
                // 这块小字根本不出现，不影响界面上任何东西。
                if !probe.isEmpty {
                    Text(probe)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 7))
                        .padding(.horizontal, 8)
                        .padding(.bottom, 26)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            // v2.6.2：这一页的导航栏用实色底，不要毛玻璃。
            //
            // iOS 26 的玻璃栏要在每一帧重新采样它下面的内容才算得出模糊。面板横滑时
            // 下面整个网页都在平移，等于每帧重新模糊一整条栏。换成实色以后完全不采样。
            //
            // 注意这跟面板里的磨砂是两件事：磨砂回来的是**网页里**那些卡片、底栏、弹层
            // （v2.6.3 已原样保留），这里只是 App 自己在网页上方画的那一条，面板自己的
            // 顶行本来就是白底，接上去看不出接缝。
            .toolbarBackground(Color.white, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.light, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .navBarTint()
                }
                if canManualFillLogin {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            NotificationCenter.default.post(name: .panelFillLogin, object: nil)
                        } label: {
                            Image(systemName: "key.fill")
                        }
                        .navBarTint()
                        .accessibilityLabel("填入凭据登录")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        confirmClear = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .navBarTint()
                    .accessibilityLabel("清除网页数据")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        NotificationCenter.default.post(name: .panelReload, object: nil)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .navBarTint()
                }
            }
        }
        // v2.5.5：清除网页数据的确认浮层。用自绘的 `SheetOverlay` 而不是系统
        // `confirmationDialog`——iOS 26 会把那个气泡锚到页面顶端，和 FanControl、
        // 设备面板同一个毛病。挂在 NavigationStack 外面，遮罩才会连导航栏一起压暗。
        .overlay {
            if confirmClear {
                SheetOverlay(onDismiss: { confirmClear = false }) {
                    SheetOverlayCard {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("清除网页数据？")
                                .font(.headline)
                            Text("会清掉这个面板的缓存、Cookie 和登录状态，重新载入后需要再登录一次。路由器本身的设置不会受影响。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 10) {
                            SheetOverlayButton(title: "取消") { confirmClear = false }
                            SheetOverlayButton(title: "清除并重载", tint: .red) {
                                confirmClear = false
                                NotificationCenter.default.post(name: .panelClearData, object: nil)
                            }
                        }
                    }
                }
            }
        }
        // 控制面板与路由器网页后台内置 WebView 与本地网页模板普遍按浅色设计，固定为浅色避免跟随系统深色变暗或反色。
        .preferredColorScheme(.light)
        // 打开网页或面板期间暂停后台 2 秒 SSH / curl 轮询，释放路由器 CPU 与接口并发，彻底解决加载慢与偶发白屏。
        .onAppear { model.pushSecondarySuspend() }
        .onDisappear { model.popSecondarySuspend() }
    }
}

extension Notification.Name {
    static let panelReload = Notification.Name("OpenWrtPanelReload")
    /// 清空 `WKWebsiteDataStore` 之后重新载入（v2.5.5）。
    static let panelClearData = Notification.Name("OpenWrtPanelClearData")
    /// 关闭自动填充时，用户在顶栏手动点按按钮立即填入凭据并登录（v3.9.3）。
    static let panelFillLogin = Notification.Name("OpenWrtPanelFillLogin")
}

/// 去掉滚动视图顶边那层系统「边缘薄雾」。
///
/// iOS 26 会给贴边滚动的视图顶部叠一层 10pt 上下的浅色模糊（liquid glass 的边缘效果）。
/// 控制面板里它就表现成导航栏下面多出**一条更亮的横带**。v2.5.6 把网页铺到栏下面时这层雾
/// 被放大到一百多点，更明显。
///
/// 系统的这个视图没有公开 API 可以关，只能在布局时按类名把它找出来隐藏。不引用任何
/// 版本相关的类型：老系统里根本没有这类子视图，找不到就什么也不做。已经隐藏过的不再
/// 重复写，避免 `setNeedsLayout` 打转。
///
/// v2.5.10 实锤：那条 12pt 亮带其实是**网页自己画的**（zashboard 的 `.status-bar-tint`），
/// 不是这层系统雾——所以下面这段留着当保险即可，真正修掉它的是 `cssFixScript`。
private final class EdgeFreeWebView: WKWebView {
    /// 只扫前几次布局（v2.5.11）。
    ///
    /// 扫一次要给每个子视图做一次 `String(describing:)`，那是会分配内存的；滚动、横滑
    /// 期间布局回调不便宜，几十上百次叠起来就是白白吃掉帧时间。这类系统视图只在
    /// 视图刚建起来时出现，扫四遍足够，之后彻底不干活。
    private var scanBudget = 4

    override func layoutSubviews() {
        super.layoutSubviews()
        guard scanBudget > 0 else { return }
        scanBudget -= 1
        // 先在自己身上找（这层雾平时挂在滚动视图上）；一个都没找到，再看一眼外面那层
        // 容器——有的系统版本把效果视图放在宿主视图里，不扫就漏。
        if hideEdgeEffects(in: scrollView, depth: 3) == 0, let container = superview {
            hideEdgeEffects(in: container, depth: 2)
        }
    }

    @discardableResult
    private func hideEdgeEffects(in view: UIView, depth: Int) -> Int {
        guard depth >= 0 else { return 0 }
        var hidden = 0
        for sub in view.subviews where !sub.isHidden {
            let name = String(describing: type(of: sub))
            if name.contains("EdgeEffect") || name.contains("ScrollEdge") {
                sub.isHidden = true
                hidden += 1
            } else {
                hidden += hideEdgeEffects(in: sub, depth: depth - 1)
            }
        }
        return hidden
    }
}

private struct PanelWebView: UIViewRepresentable {
    private static let sharedProcessPool = WKProcessPool()

    let url: URL
    @Binding var progress: Double
    @Binding var pageReady: Bool
    @Binding var error: String?
    /// v2.5.10：亮带的自检结果（空 = 已经没了，界面上不显示任何东西）。
    @Binding var probe: String
    var autoLoginUser: String?
    var autoLoginPassword: String?
    var autoFillOnLoad: Bool = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.processPool = Self.sharedProcessPool
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        // v2.5.10：那条 12pt 亮带是 zashboard 的 `.status-bar-tint`——一条
        // `position:fixed; top:0; height:12px; opacity:.12` 的白色薄膜，本来只给
        // Safari/PWA 铺到状态栏下面时染色用。它默认 `display:none`，靠
        // `@supports (-webkit-touch-callout:none)` 才在 iOS 上变成可见，所以别的
        // 平台看是好的，只有手机会多这么一条。
        //
        // 在**文档开始**时就挂一条 `!important` 规则盖掉它，而不是等加载完再删：
        // 那条规则什么时候被应用说不准（v2.5.9 就是等 `didFinish` 去量元素，那会儿
        // 它还是 `display:none`、高度 0，被当成「没有」跳过了，结果一直没修掉）。
        // 样式表按 `!important` 盖，先挂后挂都算数，也不会先闪一下亮带。
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.cssFixScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        let webView = EdgeFreeWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        // v2.5.11：关掉 WKWebView 自带的左右滑动前进/后退。
        //
        // 这个开关一开，WebKit 会往内容视图上装一套自己的横向手势识别器，专门用来
        // 抢「从边缘横滑」。面板里横滑是网页自己的翻页（代理/连接/日志…），两套识别器
        // 在同一个方向上互相等对方让路，手感就变成「拖一下才动、还回弹」。
        // 面板退回上一页有自己的「关闭」钮，用不上这个手势。
        webView.allowsBackForwardNavigationGestures = false
        // v2.6.3：长按链接预览也关掉。它在 WebView 里装了一套自己的手势识别器，
        // 横滑时 WebKit 还要判断「这一下是不是要唤出预览」，纯属多余，观感上没区别。
        webView.allowsLinkPreview = false
        // 不让 WKWebView 自己再叠一层安全区内边距：SwiftUI 那边已经把视口拉到底，
        // .automatic 会再缩一次，网页底栏就又浮起来、底下重新露出底色（v2.3.6）。
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.overrideUserInterfaceStyle = .light
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        context.coordinator.webView = webView
        context.coordinator.observe()
        context.coordinator.loadedURL = url
        webView.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 15))
        return webView
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.teardown(webView: uiView)
    }

    /// 盖掉 zashboard 那条 12pt「状态栏染色膜」（v2.5.10），并给翻页容器一个合成层提示。
    ///
    /// 只在文档开始时执行一次：把 `<style id="owmPanelCssFix">` 尽早塞进 `<head>`，
    /// 之后无论那条 `@supports` 规则什么时候生效，`.status-bar-tint` 都被压成
    /// `display:none!important`。文档刚开始时 `<head>` 可能还没建出来，所以先
    /// 试一次、没成就盯住 `documentElement` 的子节点变化再补，补上进就收手。
    ///
    /// ----
    ///
    /// **关于横滑卡顿的两次尝试，结论要记牢**
    ///
    /// v2.6.1：横滑时临时把毛玻璃关掉。错——开／关那一下整页外观一起变，看着闪；
    /// 而且 `html.owm-swiping *` 是通配选择器，加类／去类各触发一次全树样式重算，
    /// 手势刚起就卡一下。
    ///
    /// v2.6.2：干脆把毛玻璃常驻撤掉（`.custom-background{--app-glass:none}`）。
    /// 也不对——用户要的就是磨砂的观感，这是外观取舍，不是 bug 修复。
    ///
    /// 所以 v2.6.3 把磨砂**原样还回来**，滑动只做「不改观感」的事：给翻页容器
    /// `will-change: transform`，让它自己成为合成层，拖动时只做图层位移。
    static let cssFixScript = #"""
    (function(){
      var CSS = ':root{color-scheme:light!important}' +
        '.status-bar-tint{display:none!important}' +
        '.home-page > .overflow-hidden > .absolute{will-change:transform}';
      var ID = 'owmPanelCssFix';
      var obs = null;
      function ensure(){
        var head = document.head || document.documentElement;
        if (!head) return false;
        var el = document.getElementById(ID);
        if (el) {
          if (el.parentNode !== head) head.appendChild(el);
          return true;
        }
        el = document.createElement('style');
        el.id = ID;
        el.textContent = CSS;
        head.appendChild(el);
        return true;
      }
      function boot(){
        if (ensure()) {
          if (obs) { obs.disconnect(); obs = null; }
          return;
        }
        if (!document.documentElement) { setTimeout(boot, 10); return; }
        if (!obs) {
          obs = new MutationObserver(boot);
          obs.observe(document.documentElement, {childList: true, subtree: false});
        }
      }
      boot();
      document.addEventListener('DOMContentLoaded', ensure);
      window.addEventListener('load', ensure);
    })();
    """#

    /// ⚠️ v3.1.8：这里**不能**用 `webView.url == nil` 来判断「还没开始加载」。
    ///
    /// 面板打不开（端口没响应、手机不在路由器网内）时，那次加载是**失败**的，
    /// `webView.url` 会一直是 nil（见 `Coordinator.initialURL` 的注释）。而
    /// `updateUIView` 每轮轮询都会被调一次——代理页的数据每 2 秒回来一次、
    /// `openClash` 一变、整棵子树就更新一遍——于是每 2 秒重新 `load` 一次：
    /// 白屏 → 报错 → 白屏，用户看到的就是「不可用的时候一直在闪」。
    ///
    /// 现在改成跟 `Coordinator.loadedURL`（上一次**发起**加载用的地址）比：
    /// 同一个地址就不动它，只有面板地址真的变了（换端口 / 换 dashboard）才重载。
    /// 网页自己跳路由（zashboard 是单页应用，`webView.url` 会变）也不会被这里打断。
    func updateUIView(_ webView: WKWebView, context: Context) {
        if webView.overrideUserInterfaceStyle != .light {
            webView.overrideUserInterfaceStyle = .light
        }
        guard context.coordinator.loadedURL != url else { return }
        context.coordinator.loadedURL = url
        webView.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 15))
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let progress: Binding<Double>
        private let pageReady: Binding<Bool>
        private let error: Binding<String?>
        private let probe: Binding<String>
        private let autoLoginUser: String?
        private let autoLoginPassword: String?
        private let autoFillOnLoad: Bool
        weak var webView: WKWebView?
        private var observer: NSObjectProtocol?
        private var clearObserver: NSObjectProtocol?
        private var fillLoginObserver: NSObjectProtocol?
        private var progressObservation: NSKeyValueObservation?
        private var blankCheckWork: DispatchWorkItem?
        private var blankRecoveryUsed = false
        private var autoLoginAttempts = 0
        /// 进度条兜底（v2.6.4）：见 `armProgressWatchdog()`。
        private var progressWatchdog: DispatchWorkItem?
        private var progressRounds = 0
        private var hasLoadedOnce = false
        /// 首次请求的地址：网页加载失败时 `webView.url` 是 nil，清除后还得有处可回。
        private let initialURL: URL
        /// 上一次**发起**加载用的地址（v3.1.8）。`webView.url` 不能当这个用：
        /// 加载失败时它恒为 nil，单页应用跳路由时它又一直在变。
        var loadedURL: URL?

        init(_ parent: PanelWebView) {
            self.progress = parent.$progress
            self.pageReady = parent.$pageReady
            self.error = parent.$error
            self.probe = parent.$probe
            self.autoLoginUser = parent.autoLoginUser
            self.autoLoginPassword = parent.autoLoginPassword
            self.autoFillOnLoad = parent.autoFillOnLoad
            self.initialURL = parent.url
        }

        func observe() {
            if let webView {
                progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        let value = view.estimatedProgress
                        if value > 0, value < 1 {
                            self.progress.wrappedValue = value
                        }
                        if value >= 0.72 {
                            self.pageReady.wrappedValue = true
                        }
                    }
                }
            }
            observer = NotificationCenter.default.addObserver(
                forName: .panelReload, object: nil, queue: .main
            ) { [weak self] _ in
                self?.error.wrappedValue = nil
                self?.pageReady.wrappedValue = false
                self?.blankRecoveryUsed = false
                // 失败页上的「重试」走这里：那次加载失败时 `webView.url` 是 nil，
                // 以前 `guard let url = webView.url` 直接返回——按了等于没按（v3.1.8 修）。
                guard let self, let webView = self.webView else { return }
                let target = webView.url ?? self.initialURL
                self.loadedURL = target
                webView.load(URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
            }
            clearObserver = NotificationCenter.default.addObserver(
                forName: .panelClearData, object: nil, queue: .main
            ) { [weak self] _ in
                self?.clearWebsiteData()
            }
            fillLoginObserver = NotificationCenter.default.addObserver(
                forName: .panelFillLogin, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.autoLoginAttempts = 0
                self.attemptAutoLogin(immediate: true)
            }
        }

        func teardown(webView: WKWebView) {
            cancelProgressWatchdog()
            blankCheckWork?.cancel()
            blankCheckWork = nil
            progressObservation?.invalidate()
            progressObservation = nil
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            if let clearObserver {
                NotificationCenter.default.removeObserver(clearObserver)
                self.clearObserver = nil
            }
            if let fillLoginObserver {
                NotificationCenter.default.removeObserver(fillLoginObserver)
                self.fillLoginObserver = nil
            }
            webView.stopLoading()
            webView.navigationDelegate = nil
        }

        /// 清空 WebKit 落盘的一切（缓存、Cookie、localStorage、IndexedDB、Service Worker），
        /// 然后跳过缓存重新载入。
        ///
        /// 只删文件不够：`URLRequest` 默认的缓存策略还会让 WebView 直接吃内存里的
        /// 那份 CSS/JS 和登录态，所以重载时显式要求忽略本地缓存，
        /// 相当于一次「硬刷新」。路由器本身的数据一点没动，清掉的只是这台手机上
        /// 关于这个网页的痕迹。
        private func clearWebsiteData() {
            cancelProgressWatchdog()
            progress.wrappedValue = 0.02
            error.wrappedValue = nil
            autoLoginAttempts = 0
            URLCache.shared.removeAllCachedResponses()
            HTTPCookieStorage.shared.removeCookies(since: .distantPast)

            let store = WKWebsiteDataStore.default()
            let types = WKWebsiteDataStore.allWebsiteDataTypes()
            store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
                DispatchQueue.main.async {
                    guard let self, let webView = self.webView else { return }
                    let target = webView.url ?? self.initialURL
                    webView.load(URLRequest(
                        url: target,
                        cachePolicy: .reloadIgnoringLocalCacheData,
                        timeoutInterval: 30
                    ))
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            error.wrappedValue = nil
            probe.wrappedValue = ""
            progress.wrappedValue = 0.05
            blankCheckWork?.cancel()
            blankCheckWork = nil
            // 首次加载给足时间（真的可能慢）；已经加载过一遍的，后面这些多是页面自己
            // 发起的重导航，两秒足够，别让用户再盯着一条死条。
            progressRounds = 0
            armProgressWatchdog(after: hasLoadedOnce ? 2.5 : 5)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            cancelProgressWatchdog()
            progress.wrappedValue = 1
            pageReady.wrappedValue = true
            hasLoadedOnce = true
            verifyTopBand()
            scheduleBlankCheck()
            if autoFillOnLoad {
                attemptAutoLogin()
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            cancelProgressWatchdog()
            blankCheckWork?.cancel()
            blankCheckWork = nil
            pageReady.wrappedValue = false
            error.wrappedValue = nil
            progress.wrappedValue = 0.08
            let target = webView.url ?? initialURL
            webView.load(URLRequest(
                url: target,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 15
            ))
        }

        private func scheduleBlankCheck() {
            blankCheckWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.blankCheckWork = nil
                self?.recoverIfStillBlank()
            }
            blankCheckWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
        }

        private func recoverIfStillBlank() {
            guard !blankRecoveryUsed, let webView else { return }
            webView.evaluateJavaScript(Self.visibleContentScript) { [weak self] result, _ in
                DispatchQueue.main.async {
                    guard let self, !self.blankRecoveryUsed, let webView = self.webView else { return }
                    let hasContent = (result as? NSNumber)?.boolValue ?? true
                    if !hasContent {
                        self.blankRecoveryUsed = true
                        self.pageReady.wrappedValue = false
                        self.progress.wrappedValue = 0.08
                        let target = webView.url ?? self.initialURL
                        webView.load(URLRequest(
                            url: target,
                            cachePolicy: .reloadIgnoringLocalCacheData,
                            timeoutInterval: 15
                        ))
                    }
                }
            }
        }

        private static let visibleContentScript = #"""
        (function(){
          var b = document.body;
          if (!b) return false;
          var text = (b.innerText || '').trim();
          if (text.length > 0) return true;
          if (b.querySelector('canvas,svg,img,input,button')) return true;
          return false;
        })();
        """#

        // MARK: - 进度条兜底（v2.6.4）

        /// 页面「看起来好了」就把进度条收掉，不再等那些永远等不到的资源。
        ///
        /// 现象：面板内容已经完整显示（代理组卡片都在），顶上那条蓝条却停在 5% 不动。
        /// 原因是 `didFinish` 要等 `load` 事件，而 `load` 会一直等所有子资源；zashboard
        /// 页面上有几个外链请求（字体 / CDN 资源），网络稍差就一直挂着，`load` 于是
        /// 永远不来，进度条也永远不走完。
        ///
        /// 进度条的意义是「还要等多久」，主文档画出来就已经没有意义了，所以给个上限：
        /// 到点检查一次，页面有内容就直接收；还在白屏、或者进度已经过半（确实在往前走）
        /// 就再等一轮，最多两轮。
        private func armProgressWatchdog(after seconds: Double) {
            progressWatchdog?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.progressWatchdog = nil
                self?.settleProgressIfPainted()
            }
            progressWatchdog = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }

        private func cancelProgressWatchdog() {
            progressWatchdog?.cancel()
            progressWatchdog = nil
        }

        private func settleProgressIfPainted() {
            guard let webView else { return }
            webView.evaluateJavaScript(Self.paintedScript) { [weak self] result, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let painted = (result as? NSNumber)?.boolValue ?? false
                    // 已经画出来、或者早就不在加载了 —— 都算加载完。
                    if painted || !webView.isLoading || self.progressRounds >= 2 {
                        self.progress.wrappedValue = 1
                        self.pageReady.wrappedValue = true
                        self.verifyTopBand()
                    } else {
                        self.progressRounds += 1
                        self.armProgressWatchdog(after: 4)
                    }
                }
            }
        }

        /// 页面有没有实际内容：body 有可见高度，或者已经有子节点且高度够。
        private static let paintedScript = #"""
        (function(){
          var b = document.body;
          if (!b) return false;
          var h = b.getBoundingClientRect().height;
          if (h > 60) return true;
          return b.children.length > 0 && document.documentElement.scrollHeight > 60;
        })();
        """#

        /// 确认那条亮带真的没了（v2.5.10）。
        ///
        /// 正常情况下 `.status-bar-tint` 已经被 `cssFixScript` 压成 `display:none`，
        /// 这里一个字符都不返回，界面上不会多出任何东西。万一哪天主题改了类名、
        /// 或者有别的样式把它顶回可见，就现场再按一次，并把「它还在、多高、什么
        /// 定位、我们的样式有没有注进去」写进底部小字——只有出问题时才看得到。
        private func verifyTopBand() {
            guard let webView else { return }
            webView.evaluateJavaScript(Self.checkScript) { [weak self] result, _ in
                guard let self, let text = result as? String, !text.isEmpty else { return }
                DispatchQueue.main.async { self.probe.wrappedValue = text }
            }
        }

        /// 只看那条薄膜还在不在。被 `<style>` 压成 `display:none` 就什么也不返回。
        private static let checkScript = #"""
        (function(){
          var els = document.querySelectorAll('.status-bar-tint');
          if (!els.length) return '';
          var out = [];
          for (var i = 0; i < els.length; i++) {
            var el = els[i];
            var st = getComputedStyle(el);
            if (st.display === 'none' || st.visibility === 'hidden') continue;
            var r = el.getBoundingClientRect();
            out.push('h' + Math.round(r.height) + ' ' + st.position + ' op' + st.opacity);
            el.style.setProperty('display', 'none', 'important');
          }
          if (!out.length) return '';
          var fix = document.getElementById('owmPanelCssFix') ? 'css=ok' : 'css=missing';
          return 'tint 还在 ' + out.join(' / ') + ' ; ' + fix;
        })();
        """#

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
            cancelProgressWatchdog()
            self.error.wrappedValue = error.localizedDescription
            progress.wrappedValue = 0
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
            cancelProgressWatchdog()
            self.error.wrappedValue = error.localizedDescription
            progress.wrappedValue = 0
        }

        /// 自动填登录（v3.6.4：补上 GL 官方后台）。
        ///
        /// 两套界面的登录方式完全不同，脚本里各走一支：
        ///
        /// 1. **LuCI**：标准表单，`input[name=luci_username]` / `luci_password`，
        ///    填完 `form.submit()` 就行。
        /// 2. **GL 官方后台**（80 端口那套 Vue + Element UI）：输入框**没有 name 属性**，
        ///    提交也不走表单，而是 `.login-btn` 上挂着 `handleLogin`——它自己
        ///    `challenge` → `crypt` → `getHash` 计算摘要再 `login`。
        ///    所以这里只能「像人一样填、再点按钮」：给 `input` 派发原生的 `input` 事件让
        ///    `v-model` 收到值，然后 `click()` 那颗按钮，摘要由页面自己算。
        ///    以前只认 `input[name=username]`，官方页永远匹配不上，就是「80 端口不会自动登录」。
        ///
        /// 失败（表单还没渲染出来）返回 false，Swift 这边隔一会儿再试一次。
        private func attemptAutoLogin(immediate: Bool = false) {
            guard let webView,
                  let user = autoLoginUser, !user.isEmpty,
                  let password = autoLoginPassword, !password.isEmpty,
                  autoLoginAttempts < 4 else { return }
            autoLoginAttempts += 1

            let delay = (immediate && autoLoginAttempts == 1) ? 0.05 : 0.45 * Double(autoLoginAttempts)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
                guard let self, let webView else { return }
                let script = """
                (function(){
                  var USER=\(Self.jsString(user));
                  var PASS=\(Self.jsString(password));

                  // ---- ① LuCI：标准表单，直接提交 ----
                  var u=document.querySelector('input[name="luci_username"]')||document.querySelector('input[name="username"]');
                  var p=document.querySelector('input[name="luci_password"]')||document.querySelector('input[name="password"]');
                  if(u&&p&&u.form){
                    u.value=USER;
                    p.value=PASS;
                    u.form.submit();
                    return true;
                  }

                  // ---- ② GL 官方后台：Vue + Element UI ----
                  // 输入框长得像 <div class="el-input inp"><input class="el-input__inner"></div>，
                  // 既没有 name 也没有 id，只能从登录卡片里按 type 认。
                  var scope=document.querySelector('.login-form')||document.querySelector('.form-container');
                  if(!scope){return false;}
                  var inputs=scope.querySelectorAll('input');
                  if(!inputs.length){return false;}

                  var pw=null, un=null;
                  for(var i=0;i<inputs.length;i++){
                    var t=(inputs[i].getAttribute('type')||'text').toLowerCase();
                    if(t==='password'){ if(!pw){pw=inputs[i];} }
                    else if(!un){ un=inputs[i]; }
                  }
                  if(!pw){return false;}

                  function fire(el,v){
                    el.value=v;
                    el.dispatchEvent(new Event('input',{bubbles:true}));
                    el.dispatchEvent(new Event('change',{bubbles:true}));
                  }

                  // 企业版固件（firmwareCategory 2b）才有用户名那一行，普通机型是密码单框。
                  if(un&&!un.value){ fire(un,USER); }
                  fire(pw,PASS);

                  var btn=document.querySelector('.login-btn button')
                       || document.querySelector('.login-btn .btn-item')
                       || document.querySelector('.login-btn');
                  if(!btn){return false;}
                  // 等 v-model 落到组件状态上再点，紧接着点会 validate 到旧值。
                  setTimeout(function(){
                    btn.click();
                    // 兜底：点完还停在登录页，说明那颗按钮没接住 click（不同版本的
                    // gl-button 结构不一样）。官方页在密码框上挂了 Enter 键的 keyup，
                    // 直接派发一次键盘事件，效果等于用户按回车。
                    setTimeout(function(){
                      if(!document.querySelector('.login-form')){return;}
                      pw.dispatchEvent(new KeyboardEvent('keyup',{
                        key:'Enter', code:'Enter', keyCode:13, which:13, bubbles:true
                      }));
                    },1600);
                  },120);
                  return true;
                })();
                """
                webView.evaluateJavaScript(script) { [weak self] result, _ in
                    if (result as? Bool) != true {
                        self?.attemptAutoLogin()
                    }
                }
            }
        }

        private static func jsString(_ value: String) -> String {
            guard let data = try? JSONSerialization.data(
                withJSONObject: [value],
                options: []
            ), let json = String(data: data, encoding: .utf8),
               json.count >= 2 else {
                return "\"\""
            }
            return String(json.dropFirst().dropLast())
        }

        deinit {
            progressWatchdog?.cancel()
            blankCheckWork?.cancel()
            progressObservation?.invalidate()
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            if let clearObserver {
                NotificationCenter.default.removeObserver(clearObserver)
            }
            if let fillLoginObserver {
                NotificationCenter.default.removeObserver(fillLoginObserver)
            }
        }
    }
}
