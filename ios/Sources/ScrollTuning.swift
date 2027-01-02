import SwiftUI
import UIKit

/// 调滚动手感：**保留橡皮筋回弹**，但只在「内容真的比一屏长」时才允许下拉。
///
/// 历史（别踩回去）：
/// - v2.1.13 删掉 `.refreshable` 之后，用户连着两次反馈「下拉还是会跳一下」。
/// - v2.1.17 干脆把 `bounces` 关了 —— 下拉彻底不动。用户回：
///   「需要回弹效果，但是不要下拉刷新，保留现在布局」。
/// - v2.1.18 改成只关 `alwaysBounceVertical`（短内容不弹、长内容正常弹）。
/// - **v2.3.0 曾在这里「冻结内容边距」**：读 `adjustedContentInset` → 切成 `.never`
///   → 再手工写 `contentInset`，想让系统没法在回弹收尾时改边距。
///   结果整片界面坏掉：页面内容整体挪位（标题被顶到状态栏下、最后一张卡被底栏压住），
///   **而且所有触控都错位** —— 手指点的位置和实际响应的地方对不上。
///
///   为什么错位：内容是按 `contentInset` 挪过去的，但系统给「滚动边缘效果」（顶部那层
///   柔边模糊）和悬浮底栏的玻璃层算的还是**原来那份**安全区/边距。于是画面挪了、
///   遮在画面上的那两层没挪，两层在它们原来占的矩形里继续吃点击 ——
///   用户点页面顶部的刷新按钮，命中的是那条模糊带；点底栏上方的卡片，命中的是底栏。
///   **`contentInsetAdjustmentBehavior` 和 `contentInset` 这两个东西，
///   SwiftUI 的 ScrollView 不能碰。** 想要什么位置就用 SwiftUI 自己的布局去要。
///
/// 所以 v2.3.1 把冻结整段删了，只留下面两件纯开关。
/// 那一跳（约 44pt，正好一条导航栏）最后是在 v2.3.3 从布局上治的：三个根页的标题搬进导航栏、
/// 导航栏常驻，根页和二级页的顶部安全区一样大，push/pop 没有可变的量。见 `Glass.swift` 的 `pageChrome`。
///
/// 用法：挂在**滚动内容**（`ScrollView` 里那个 `VStack`）的 background 上：
///
/// ```swift
/// ScrollView { VStack { … }.background(ScrollBounceTuning()) }
/// ```
///
/// 不能挂在 `ScrollView` 自己的 `.background` 上——那样 UIView 在 UIScrollView **外面**，
/// 顺父链找不到它。为什么在 `didMoveToWindow` / `layoutSubviews` 里做、而不是 `updateUIView`：
/// SwiftUI 会复用这个 UIView，进窗口那一刻父链才稳定。
struct ScrollBounceTuning: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = BounceTuningView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? BounceTuningView)?.apply()
    }
}

private final class BounceTuningView: UIView {
    /// 上限：防止父链异常时死循环。
    private static let maxDepth = 12

    /// 找到的滚动视图，缓存下来（弱持有：真被换掉就自动失效，重新爬链）。
    /// v2.2.0 加的：`layoutSubviews` 在滚动/数据刷新时会被反复调用，
    /// 每次都从 superview 往上爬三四层纯属白烧 CPU，缓存之后每次只读两个布尔值。
    private weak var cachedScroll: UIScrollView?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            cachedScroll = nil
            return
        }
        apply()
    }

    /// 兜底：SwiftUI 在内容尺寸变化时会重排这个 UIView，顺手再设一次，
    /// 防止系统在某次布局里把 `alwaysBounceVertical` 改回 true（`apply` 里有判断，不会重复写）。
    override func layoutSubviews() {
        super.layoutSubviews()
        apply()
    }

    /// 只碰这两个开关。
    ///
    /// ⚠️ **绝对不要**在这里写 `contentInset` / `contentInsetAdjustmentBehavior` /
    /// `contentOffset` / `transform`。v2.3.0 试过，整片界面的点击全部错位（原因见文件头注释）。
    func apply() {
        guard let scroll = scrollView() else { return }
        ScrollBoostCenter.shared.adopt(scroll)
        // 只在确实需要时才写，避免每次布局都触发一次 setter。
        if !scroll.bounces { scroll.bounces = true }
        if scroll.alwaysBounceVertical { scroll.alwaysBounceVertical = false }
        if scroll.showsVerticalScrollIndicator { scroll.showsVerticalScrollIndicator = false }
        if scroll.showsHorizontalScrollIndicator { scroll.showsHorizontalScrollIndicator = false }
    }

    private func scrollView() -> UIScrollView? {
        if let scroll = cachedScroll { return scroll }
        var node: UIView? = superview
        var depth = 0
        while let current = node, depth < Self.maxDepth {
            if let scroll = current as? UIScrollView {
                cachedScroll = scroll
                return scroll
            }
            node = current.superview
            depth += 1
        }
        return nil
    }
}

// MARK: - 分页二级页原生右滑返回（v4.3.2 引入，v4.4.4 统一收口为一个导航控制器一个协调者）
//
// 目标（用户原话：「二级页可以在屏幕中间通过手势左右切页面，但是到了最左边的页面
// 使用原生的中间向右滑就可以返回上级页」）：
// - 非最左页：左右拖 = 分页滚动，向右拖回上一页签，不退出页面；
// - 最左页：向左拖 = 翻到下一页签；向右拖 = 系统原生交互式返回（跟手、可取消）；
// - 屏幕左边缘右滑：始终是系统边缘返回（`interactivePopGestureRecognizer`）；
// - 分页页再 push 出来的子页：完全按系统默认来，中间右滑能正常返回。
//
// 结构（v4.4.4 收口，别再回到「每页/每个子页各自去开关系统手势」的补丁写法）：
// - 分页页只在容器上挂一次 `.pagedLeadingBack`，登记一个宿主视图（`PagedBackHostView`）；
// - 每个 `UINavigationController` 只有一个 `PagedBackCoordinator`（associated object），
//   它是唯一决定下面两件事的地方：
//     1) 系统内容区返回手势（`interactiveContentPopGestureRecognizer`）开还是关；
//     2) 闸门挂在哪个分页滚动视图上、是否生效。
//   每次对账都只看**当前栈顶页面**（`nav.topViewController`）：
//     · 栈顶是已登记的分页页 → 按它的 `isAtLeading` 同时开关闸门与系统内容区返回；
//     · 栈顶是别的页面（分页页推出来的子页、根页……）→ 系统内容区返回恢复为开、闸门停用。
//   所以「子页右滑返回被父页关掉」在结构上不会发生，子页上不需要、也不再挂任何恢复补丁。
// - v4.4.5：① 分页页是否在栈顶额外看 SwiftUI `onAppear`/`onDisappear`（视图树在 push
//   转场期间可能把被盖住的上一页误判成栈顶）；② 栈顶是子页时，页内竖向滚动视图的 pan
//   统一 `require(toFail: interactiveContentPopGestureRecognizer)`——`Form` / `TextEditor`
//   的 pan 会先吃掉横向拖动，导致中间右滑返回失效（订阅编辑页即此因）。
// - 触发对账的全是系统事实：登记/注销（窗口变化）、是否最左页变化、布局、
//   `UINavigationControllerDidShowViewControllerNotification`。全部幂等，没有定时器。
//
// 为什么要有闸门（历史，别踩回去）：
// - iOS 26 的 `TabView(.page)` 底层是横向 `UIScrollView`。系统内容区右滑返回在分页 pan
//   仍可识别时不会接手；反过来只让分页 pan 等系统返回失败也没用（v4.3.1 实测两边都不动）。
// - 闸门是只认「最左页 + 向右水平拖」的 pan：它起手让分页 pan 立刻失败，并与系统内容区返回
//   同时识别（`shouldRecognizeSimultaneouslyWith`），由系统原生转场跟手推回上一页。
// - 兜底：系统这次没接手（`transitionCoordinator == nil`）时，松手按位移/速度调 `dismiss()`。
// - 非最左页：系统内容区返回关闭，中间右滑只翻页签。
// - v4.2.8 的自建 pan + 手写阈值 + 手动 pop 早删了；别再走回去。

extension View {
    /// 挂在带 `TabView(.page)` 的二级页分页容器上（整个页面只挂这一处）。
    /// - Parameters:
    ///   - isAtLeading: 当前是否停在最左边那一页。
    ///   - onFallbackBack: 系统原生交互式返回没有接手时的兜底返回（传 `dismiss()`）。
    func pagedLeadingBack(isAtLeading: Bool, onFallbackBack: @escaping () -> Void) -> some View {
        modifier(PagedLeadingBackModifier(isAtLeading: isAtLeading, onFallbackBack: onFallbackBack))
    }
}

/// 页面级可见性（v4.4.5）：`onAppear` / `onDisappear` 是判断「分页页是否被更深一层
/// 子页盖住」最可靠的 SwiftUI 事实。
///
/// 为什么不能只看 UIKit 视图树：push 子页（订阅编辑、节点详情……）后，上一页的视图
/// 在转场期间/之后仍可能挂在窗口里，`isDescendant(of: topViewController.view)` 会把
/// 被盖住的分页页误判成栈顶——协调者于是按旧页的 `isAtLeading` 把系统内容区返回关掉，
/// 子页的中间右滑就失效（用户 2027-01-02 反馈「编辑代理不能中间右滑返回」）。
/// 分页页 `onDisappear` 时置为不可见 → 协调者立刻回到 idle（系统返回恢复）；
/// `onAppear`（子页返回 / 切回标签）再按 `isAtLeading` 对账。
private final class PagedBackVisibility {
    var isVisible = true
    weak var host: PagedBackHostView?

    func setVisible(_ value: Bool) {
        guard isVisible != value else { return }
        isVisible = value
        host?.pageVisibilityChanged()
    }
}

private struct PagedLeadingBackModifier: ViewModifier {
    let isAtLeading: Bool
    let onFallbackBack: () -> Void
    @State private var visibility = PagedBackVisibility()

    func body(content: Content) -> some View {
        content
            .background(PagedLeadingBackBridge(isAtLeading: isAtLeading,
                                               onFallbackBack: onFallbackBack,
                                               visibility: visibility))
            .onAppear { visibility.setVisible(true) }
            .onDisappear { visibility.setVisible(false) }
    }
}

private struct PagedLeadingBackBridge: UIViewRepresentable {
    let isAtLeading: Bool
    let onFallbackBack: () -> Void
    let visibility: PagedBackVisibility

    func makeUIView(context: Context) -> UIView {
        let view = PagedBackHostView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.fallback = onFallbackBack
        view.bind(visibility: visibility)
        view.setAtLeading(isAtLeading)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let host = uiView as? PagedBackHostView else { return }
        host.fallback = onFallbackBack
        host.bind(visibility: visibility)
        host.setAtLeading(isAtLeading)
    }
}

/// 分页容器登记到导航控制器协调者的宿主视图（透明、不参与交互）。
private final class PagedBackHostView: UIView {
    var fallback: (() -> Void)?
    private(set) var isAtLeading = true
    private var visibility: PagedBackVisibility?
    private weak var coordinator: PagedBackCoordinator?

    func bind(visibility: PagedBackVisibility) {
        if self.visibility !== visibility {
            self.visibility = visibility
            visibility.host = self
        }
    }

    func pageVisibilityChanged() {
        coordinator?.recompute()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            coordinator?.unregister(self)
            coordinator = nil
        } else {
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil else { return }
        attach()
    }

    func setAtLeading(_ value: Bool) {
        guard isAtLeading != value else { return }
        isAtLeading = value
        coordinator?.recompute()
    }

    private func attach() {
        guard window != nil, let nav = findNavigationController() else { return }
        let target = nav.pagedBackCoordinator
        if coordinator !== target {
            coordinator?.unregister(self)
            coordinator = target
            target.register(self)
        } else {
            target.recompute()
        }
    }

    /// 本页是否处在导航栈顶（被更深一层子页盖住时为 false）。
    func isOnTop(of nav: UINavigationController) -> Bool {
        guard visibility?.isVisible ?? true else { return false }
        guard window != nil else { return false }
        guard let top = nav.topViewController, let topView = top.view, topView.window != nil else { return false }
        if isDescendant(of: topView) { return true }
        // SwiftUI 可能把宿主放在子 hosting controller 里：沿响应链按 VC 归属再确认一次
        var responder: UIResponder? = self
        while let current = responder {
            if let vc = current as? UIViewController {
                if vc === top { return true }
                if let view = vc.view, view.isDescendant(of: topView) { return true }
                var parent = vc.parent
                while let p = parent {
                    if p === top { return true }
                    parent = p.parent
                }
            }
            responder = current.next
        }
        return false
    }

    private func findNavigationController() -> UINavigationController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let nav = current as? UINavigationController { return nav }
            if let vc = current as? UIViewController, let nav = vc.navigationController { return nav }
            responder = current.next
        }
        return nil
    }
}

// MARK: - 每个导航控制器一个协调者

private var pagedBackCoordinatorKey: UInt8 = 0

extension UINavigationController {
    fileprivate var pagedBackCoordinator: PagedBackCoordinator {
        if let existing = objc_getAssociatedObject(self, &pagedBackCoordinatorKey) as? PagedBackCoordinator {
            return existing
        }
        let created = PagedBackCoordinator(nav: self)
        objc_setAssociatedObject(self, &pagedBackCoordinatorKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }
}

private final class PagedBackCoordinator: NSObject {
    private static let navDidShow = Notification.Name("UINavigationControllerDidShowViewControllerNotification")

    private weak var nav: UINavigationController?
    private var hosts: [WeakHost] = []
    private weak var wiredPager: UIScrollView?
    private var gate: LeadingPageBackGate?
    /// 已挂过「给系统内容区返回让路」的子页滚动视图（弱引用，页面销毁自动出表）。
    private let yieldedScrolls = NSHashTable<UIScrollView>.weakObjects()

    private struct WeakHost {
        weak var value: PagedBackHostView?
    }

    init(nav: UINavigationController) {
        self.nav = nav
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleNavDidShow),
            name: PagedBackCoordinator.navDidShow,
            object: nav
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        detachGate()
        restoreSystemContentPop()
    }

    func register(_ host: PagedBackHostView) {
        hosts.removeAll { $0.value == nil || $0.value === host }
        hosts.append(WeakHost(value: host))
        recompute()
    }

    func unregister(_ host: PagedBackHostView) {
        hosts.removeAll { $0.value == nil || $0.value === host }
        recompute()
    }

    @objc private func handleNavDidShow() {
        recompute()
        // 转场结束后 SwiftUI 可能还要重排一层；下一轮主队列再幂等对账一次。
        DispatchQueue.main.async { [weak self] in self?.recompute() }
    }

    /// 唯一对账入口：按「当前栈顶 + 是否最左页」决定闸门与系统内容区返回手势。
    ///
    /// **转场中一律冻结（v4.4.6）**：交互式 pop 已经开始跟手时，下层分页页的
    /// `onAppear` / `layoutSubviews` / 异步补账都可能再触发一次 `recompute()`。
    /// 如果这时按「分页页非最左页」把 `interactiveContentPopGestureRecognizer.isEnabled`
    /// 关掉，或改写一个已开始识别的滚动 pan 的依赖，UIKit 会直接取消正在进行的
    /// 返回转场——表现就是「右滑一点然后弹回去」（用户 2027-01-02 反馈）。
    /// 转场结束后 `UINavigationControllerDidShowViewControllerNotification` 会再对账，
    /// 所以这里直接返回不会漏状态。
    func recompute() {
        hosts.removeAll { $0.value == nil }
        guard let nav, nav.transitionCoordinator == nil else { return }
        guard let top = nav.topViewController, let topView = top.view, topView.window != nil else {
            idle()
            return
        }

        let active = hosts.compactMap { $0.value }.first { $0.isOnTop(of: nav) }
        guard let active else {
            // 栈顶不是分页页（子页 / 根页……）：系统默认行为，闸门停用
            idle()
            return
        }

        if let pager = findPagingScrollView(in: topView), wiredPager !== pager {
            wire(scroll: pager, nav: nav)
        }
        gate?.onFallbackPop = { [weak active] in active?.fallback?() }

        let allowBack = active.isAtLeading
        gate?.isAtLeading = allowBack
        gate?.isEnabled = allowBack
        setSystemContentPop(enabled: allowBack)
    }

    /// 没有分页页在栈顶：闸门停用、系统内容区返回恢复默认开，
    /// 并让栈顶子页自己的滚动视图给系统返回让路。
    private func idle() {
        gate?.isAtLeading = false
        gate?.isEnabled = false
        gate?.onFallbackPop = nil
        setSystemContentPop(enabled: true)
        yieldChildScrollsToContentPop()
    }

    /// 栈顶是子页 / 根页（非分页页）时，把页内竖向滚动视图的 pan 挂到系统内容区返回之后。
    ///
    /// 为什么（v4.4.5，用户反馈「编辑代理不能中间右滑返回」）：iOS 26 的
    /// `interactiveContentPopGestureRecognizer` 虽然挂在导航控制器上，但它要和页面里的
    /// pan 抢触摸——`Form` 背后的集合视图、`TextEditor` 的 `UITextView` 等会先把这次
    /// 横向拖动当成自己的 pan 吃掉，系统返回就拿不到，表现就是「中间右滑没反应」。
    /// 对竖向滚动视图调用 `pan.require(toFail: contentPop)`（Apple 文档建议的用法）：
    /// 向右拖时系统返回先识别并跟手转场；上下滚动时 contentPop 很快失败，滚动照常。
    ///
    /// 只处理**竖向**滚动容器：分页滚动视图（`isPagingEnabled`）与横向可滚容器
    /// （`contentSize.width > bounds.width` / `alwaysBounceHorizontal`）一律跳过，
    /// 它们的手势归属由分页页自己的闸门逻辑负责。
    private func yieldChildScrollsToContentPop() {
        guard let nav, nav.transitionCoordinator == nil, nav.viewControllers.count > 1,
              let content = nav.interactiveContentPopGestureRecognizer, content.isEnabled,
              let topView = nav.topViewController?.view, topView.window != nil else { return }
        wireChildScrolls(in: topView, contentPop: content)
        // 表单 / 惰性容器可能在转场完成后才建出内部滚动视图，下一轮主队列再幂等补一次。
        DispatchQueue.main.async { [weak self] in
            guard let self, let nav = self.nav, nav.transitionCoordinator == nil,
                  nav.viewControllers.count > 1,
                  let content = nav.interactiveContentPopGestureRecognizer, content.isEnabled,
                  content.state == .possible,
                  let topView = nav.topViewController?.view, topView.window != nil else { return }
            self.wireChildScrolls(in: topView, contentPop: content)
        }
    }

    private func wireChildScrolls(in view: UIView, contentPop: UIGestureRecognizer) {
        if let scroll = view as? UIScrollView, !yieldedScrolls.contains(scroll) {
            let horizontal = scroll.isPagingEnabled
                || scroll.alwaysBounceHorizontal
                || scroll.contentSize.width > scroll.bounds.width + 1
            if !horizontal {
                let pan = scroll.panGestureRecognizer
                // 只给尚未开始识别的手势建立依赖；动一个正在识别的 pan 会打断跟手转场。
                if pan !== contentPop, pan.state == .possible, contentPop.state == .possible {
                    pan.require(toFail: contentPop)
                    yieldedScrolls.add(scroll)
                }
            }
        }
        for sub in view.subviews {
            wireChildScrolls(in: sub, contentPop: contentPop)
        }
    }

    private func setSystemContentPop(enabled: Bool) {
        guard let content = nav?.interactiveContentPopGestureRecognizer else { return }
        if content.isEnabled != enabled { content.isEnabled = enabled }
    }

    private func restoreSystemContentPop() {
        guard let content = nav?.interactiveContentPopGestureRecognizer, !content.isEnabled else { return }
        content.isEnabled = true
    }

    private func detachGate() {
        if let g = gate {
            g.isEnabled = false
            g.view?.removeGestureRecognizer(g)
        }
        gate = nil
        wiredPager = nil
    }

    /// 给分页滚动视图挂闸门，并让分页自己的 pan 与页内其它 pan/swipe 等闸门失败。
    private func wire(scroll: UIScrollView, nav: UINavigationController) {
        detachGate()
        let g = LeadingPageBackGate(target: nil, action: nil)
        g.pager = scroll
        g.navigation = nav
        scroll.addGestureRecognizer(g)
        gate = g
        wiredPager = scroll

        // 屏幕左边缘的系统返回优先于分页拖动
        if let edgePop = nav.interactivePopGestureRecognizer {
            scroll.panGestureRecognizer.require(toFail: edgePop)
        }
        // 内容区右滑的系统返回也优先于分页拖动（闸门失败时由它接手）
        if let contentPop = nav.interactiveContentPopGestureRecognizer {
            scroll.panGestureRecognizer.require(toFail: contentPop)
        }
        // 关键：分页自己的 pan（以及页内其它 pan/swipe）必须先等闸门失败。
        // 最左页向右拖时闸门起手 → 分页 pan 立刻失败；其它方向闸门立刻失败 → 分页照常。
        scroll.panGestureRecognizer.require(toFail: g)
        for rec in scroll.gestureRecognizers ?? [] {
            guard rec !== g, rec !== scroll.panGestureRecognizer else { continue }
            if rec is UIPanGestureRecognizer || rec is UISwipeGestureRecognizer {
                rec.require(toFail: g)
            }
        }
    }

    /// 取栈顶页面视图树里**最外层**的分页滚动视图（`TabView(.page)` 自己的横向滚动容器）。
    private func findPagingScrollView(in root: UIView) -> UIScrollView? {
        if let scroll = root as? UIScrollView, scroll.isPagingEnabled, !(scroll is UITextView) {
            return scroll
        }
        for sub in root.subviews {
            if let hit = findPagingScrollView(in: sub) { return hit }
        }
        return nil
    }
}

/// 闸门：一个只认「最左页 + 向右水平拖」的 pan。
/// 它不负责转场，只负责在起手时把分页滚动视图的 pan 顶失败，
/// 让系统内容区右滑返回（或兜底 `dismiss()`）接手。
private final class LeadingPageBackGate: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    var isAtLeading = true
    weak var pager: UIScrollView?
    weak var navigation: UINavigationController?
    var onFallbackPop: (() -> Void)?

    /// 屏幕左边缘留给系统边缘返回，闸门不抢这一段起手的触摸。
    private static let systemEdgeLeadingWidth: CGFloat = 24
    private var pendingFallbackPop = false

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        delegate = self
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        addTarget(self, action: #selector(handlePan))
    }

    @objc private func handlePan() {
        switch state {
        case .began:
            pendingFallbackPop = false
            // 等一轮主循环：系统内容区返回若已接手交互式返回，transitionCoordinator 会非空
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.state == .began || self.state == .changed else { return }
                if self.navigation?.transitionCoordinator == nil {
                    self.pendingFallbackPop = true
                }
            }
        case .ended:
            if pendingFallbackPop, let nav = navigation, nav.transitionCoordinator == nil {
                let t = translation(in: view)
                let v = velocity(in: view)
                if t.x > 56 || (t.x > 24 && v.x > 380) {
                    pendingFallbackPop = false
                    onFallbackPop?()
                }
            }
            pendingFallbackPop = false
        case .cancelled, .failed:
            pendingFallbackPop = false
        default:
            break
        }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === self else { return true }
        guard isAtLeading,
              let pager = pager ?? (view as? UIScrollView),
              let nav = navigation,
              nav.viewControllers.count > 1,
              nav.transitionCoordinator == nil,
              !pager.isDecelerating,
              !pager.isDragging
        else { return false }

        // 必须停在最左页（以滚动位置为准，状态值只做兜底）
        let minX = -pager.adjustedContentInset.left
        guard pager.contentOffset.x <= minX + 1.5 else { return false }

        let t = translation(in: pager)
        let v = velocity(in: pager)
        let vx = abs(v.x) > 0.5 ? v.x : t.x
        let vy = abs(v.x) > 0.5 ? v.y : t.y
        guard vx > 0, abs(vx) > abs(vy) * 0.9 else { return false }
        return true
    }

    /// 只接普通内容区域的触摸：
    /// - 屏幕左边缘留给系统边缘返回；
    /// - 开关/滑块/输入框等 `UIControl`、文本视图让给控件自己；
    /// - 页内嵌套的横向可滚动容器（如横向 chip 条）让给它自己。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === self else { return true }
        let windowPoint = touch.location(in: nil)
        if windowPoint.x <= Self.systemEdgeLeadingWidth { return false }
        let pagerView = pager ?? view
        var node = touch.view
        while let current = node, current !== pagerView {
            if current is UIControl || current is UITextView || current is UITextField { return false }
            if let scroll = current as? UIScrollView, scroll !== pagerView {
                if scroll.contentSize.width > scroll.bounds.width + 1 || scroll.alwaysBounceHorizontal {
                    return false
                }
            }
            node = current.superview
        }
        return true
    }

    /// 与系统内容区右滑返回同时识别：闸门起手让分页 pan 失败，系统返回照常驱动跟手转场。
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === self else { return false }
        if otherGestureRecognizer === navigation?.interactiveContentPopGestureRecognizer { return true }
        if otherGestureRecognizer === navigation?.interactivePopGestureRecognizer { return true }
        return false
    }
}
