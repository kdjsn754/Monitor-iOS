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

// MARK: - 分页二级页原生右滑返回（v4.3.2）
//
// 目标（用户原话：「二级页可以在屏幕中间通过手势左右切页面，但是到了最左边的页面
// 使用原生的中间向右滑就可以返回上级页」）：
// - 非最左页：左右拖 = 分页滚动，向右拖回上一页签，不退出页面；
// - 最左页：向左拖 = 翻到下一页签；**向右拖** = 系统原生的交互式返回（跟手、可取消）；
// - 屏幕左边缘右滑：始终是系统边缘返回（`interactivePopGestureRecognizer`）。
//
// 为什么 v4.3.1 没生效、v4.3.2 必须加一个「闸门」(gate)：
// - iOS 26 的 `TabView(.page)` 底层是横向 `UIScrollView`。系统的内容区右滑返回
//   （`interactiveContentPopGestureRecognizer`）在分页滚动视图的 pan 仍处于可识别状态时
//   不会接手；光让「分页 pan 等系统返回失败」是反的 —— 结果两边都不动。
// - v4.3.2 照运行时验证过的做法（Lightlist 的 `PagerBackSwipeGestureRecognizer`）：
//   在分页滚动视图上加一个只认「最左页 + 向右水平拖」的闸门 pan，让分页滚动视图自己的 pan
//   以及页内其它 pan/swipe 都 `require(toFail: 闸门)`。
//   闸门一起手 → 分页 pan 立刻失败、手指不会带着分页回弹；闸门与系统内容返回手势
//   `shouldRecognizeSimultaneouslyWith = true` → 系统原生交互式返回接管，跟手推回上一页。
// - 兜底：如果系统内容返回手势这次没有接手（`transitionCoordinator == nil`），松手时调
//   SwiftUI 的 `dismiss()`（由调用方传入 `@Environment(\.dismiss)`），保证一定能返回，
//   并且走 SwiftUI 自己的导航状态，不会让 `.navigationDestination(isPresented:)` 卡死。
// - 非最左页把系统内容返回手势 `isEnabled = false`（只在栈顶 + 非最左页时关），
//   防止在第二页向右拖回上一页签时被系统当成退出页面；被更深一层页面盖住或离屏时恢复默认。
//
// 历史：v4.2.8 自建 pan + 手写阈值 + 手动 `popViewController`，不跟手、容易误触、绕过
// SwiftUI 状态，已整段删除；v4.3.1 只设了失败依赖没有闸门，最左页右滑没反应。别再走回去。

extension View {
    /// 挂在带 `TabView(.page)` 的二级页分页容器上。
    /// - Parameters:
    ///   - isAtLeading: 当前是否停在最左边那一页。
    ///   - onFallbackBack: 系统原生交互式返回没有接手时的兜底返回（传 `dismiss()`）。
    func pagedLeadingBack(isAtLeading: Bool, onFallbackBack: @escaping () -> Void) -> some View {
        background(PagedLeadingBackBridge(isAtLeading: isAtLeading, onFallbackBack: onFallbackBack))
    }
}

struct PagedLeadingBackBridge: UIViewRepresentable {
    let isAtLeading: Bool
    let onFallbackBack: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = PagedLeadingBackProbeView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onFallbackBack = onFallbackBack
        view.setAtLeading(isAtLeading)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let probe = uiView as? PagedLeadingBackProbeView else { return }
        probe.onFallbackBack = onFallbackBack
        probe.setAtLeading(isAtLeading)
    }
}

private final class PagedLeadingBackProbeView: UIView {
    /// 导航栈显示完成通知（避开 SDK 里不同的 Swift 导入名，直接用 ObjC 原名）。
    fileprivate static let navDidShow = Notification.Name("UINavigationControllerDidShowViewControllerNotification")

    var onFallbackBack: (() -> Void)?

    private var atLeading = true
    private weak var nav: UINavigationController?
    private weak var pager: UIScrollView?
    private var gate: LeadingPageBackGate?

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        // v4.4.3：离屏前（被更深的子页盖住时 UIKit 会把本页视图移出窗口）先把系统内容区返回手势恢复。
        // didMoveToWindow 之后才 teardown；万一本视图没走到 didMoveToWindow（或通知没到），
        // 这一步能保证「整条导航控制器的内容区右滑返回」不会带着 isEnabled=false 漏给子页。
        if newWindow == nil {
            restoreSystemContentPop()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            teardown()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.sync()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil else { return }
        sync()
    }

    deinit {
        teardown()
    }

    func setAtLeading(_ value: Bool) {
        atLeading = value
        gate?.isAtLeading = value
        guard window != nil else { return }
        sync()
    }

    /// 一次完整的对账：找导航控制器 → 找栈顶的 TabView 分页滚动视图 → 保证闸门已挂上 →
    /// 按「栈顶 + 最左页」开关系统内容区返回手势。可反复调用，全部是幂等的。
    private func sync() {
        // v4.4.2：视图已离屏时也要把系统内容区返回手势恢复回去再走——以前直接 return，
        // 若探针是在「非最左页把内容区返回关掉」之后离屏的（老代码只靠 teardown 恢复），
        // 一旦被更深一层页面盖住却没走到 teardown，上一层推出来的子页（如订阅编辑）就会一直右滑回不去。
        guard window != nil else {
            restoreSystemContentPop()
            return
        }
        if nav == nil || nav?.view.window == nil {
            let found = findNavigationController()
            if nav !== found {
                if let old = nav { NotificationCenter.default.removeObserver(self, name: PagedLeadingBackProbeView.navDidShow, object: old) }
                nav = found
                if let found {
                    NotificationCenter.default.addObserver(
                        self,
                        selector: #selector(handleNavDidShow),
                        name: PagedLeadingBackProbeView.navDidShow,
                        object: found
                    )
                }
            }
        }
        guard let nav else { return }

        guard isOnTop(of: nav) else {
            // 被更深一层页面盖住或正在离场：恢复系统默认，别影响其它页面的右滑返回
            restoreSystemContentPop()
            return
        }

        if let pager = pager, pager.window == nil || pager.superview == nil {
            self.pager = nil
        }
        if pager == nil {
            pager = findPagingScrollView(in: nav.topViewController?.view ?? nav.view)
        }
        if let scroll = pager, gate?.view !== scroll {
            wire(scroll: scroll, nav: nav)
        }

        if let content = nav.interactiveContentPopGestureRecognizer {
            let shouldEnable = atLeading
            if content.isEnabled != shouldEnable { content.isEnabled = shouldEnable }
        }
    }

    @objc private func handleNavDidShow(_ notification: Notification) {
        sync()
        // v4.4.2：didShow 那一瞬转场刚结束、视图层级/顶层判定可能还在变；隔一拍再对账一次（幂等），
        // 确保被子页盖住时内容区返回一定恢复、回到本页且非最左页时又能重新关掉。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.sync()
        }
    }

    /// 给分页滚动视图挂闸门，并让分页自己的 pan 与页内其它 pan/swipe 等闸门失败。
    private func wire(scroll: UIScrollView, nav: UINavigationController) {
        if let old = gate {
            old.view?.removeGestureRecognizer(old)
        }
        let g = LeadingPageBackGate(target: nil, action: nil)
        g.isAtLeading = atLeading
        g.pager = scroll
        g.navigation = nav
        g.onFallbackPop = { [weak self] in
            guard let self else { return }
            if self.nav?.transitionCoordinator == nil {
                self.onFallbackBack?()
            }
        }
        scroll.addGestureRecognizer(g)
        gate = g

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

    private func teardown() {
        if let old = nav {
            NotificationCenter.default.removeObserver(self, name: PagedLeadingBackProbeView.navDidShow, object: old)
        }
        if let g = gate {
            g.view?.removeGestureRecognizer(g)
        }
        gate = nil
        pager = nil
        restoreSystemContentPop()
        nav = nil
    }

    private func restoreSystemContentPop() {
        if let content = nav?.interactiveContentPopGestureRecognizer, !content.isEnabled {
            content.isEnabled = true
        }
    }

    /// 本页是否处在导航栈顶（被更深一层 push 覆盖时探针可能还短暂留在窗口里）。
    private func isOnTop(of nav: UINavigationController) -> Bool {
        guard let top = nav.topViewController, let topView = top.view, topView.window != nil else { return false }
        if isDescendant(of: topView) { return true }
        // SwiftUI 可能把探针放在子 hosting controller 里：沿响应链按 VC 归属再确认一次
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

    // MARK: - 视图树查找

    private func findNavigationController() -> UINavigationController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let nav = current as? UINavigationController { return nav }
            if let vc = current as? UIViewController, let nav = vc.navigationController { return nav }
            responder = current.next
        }
        return nil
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

// MARK: - 子页出现时恢复系统内容区右滑返回（v4.4.3）
//
// 分页二级页在非最左页会把导航控制器级的 `interactiveContentPopGestureRecognizer` 关掉
// （防止在第二页向右拖回上一页签时被系统当成退出页面）。这个开关是整条 UINavigationController
// 共享的、不是按页面来的：一旦被子页（代理配置 → 订阅编辑/添加、控制面板 → 节点详情…）盖住时
// 没来得及恢复，子页上的「中间右滑返回」就会整页失效。
//
// 这里在每个子页根上挂一个只读探针：出现时幂等地把该手势恢复为可用。
// 父页重新回到栈顶后，它自己的 `PagedLeadingBackProbeView` 会按当前是否最左页再对账一次。

extension View {
    func ensureContentPopEnabled() -> some View {
        background(ContentPopEnablerBridge())
    }
}

private struct ContentPopEnablerBridge: UIViewRepresentable {
    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.enable() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            enable()
        }

        private func enable() {
            guard window != nil else { return }
            var responder: UIResponder? = self
            var owner: UIViewController?
            var nav: UINavigationController?
            while let current = responder {
                if let controller = current as? UINavigationController {
                    if nav == nil { nav = controller }
                } else if let controller = current as? UIViewController {
                    if owner == nil { owner = controller }
                    if nav == nil { nav = controller.navigationController }
                }
                if nav != nil && owner != nil { break }
                responder = current.next
            }
            guard let nav,
                  let content = nav.interactiveContentPopGestureRecognizer,
                  !content.isEnabled
            else { return }
            // 只在本页确实位于栈顶时才恢复：返回父页后由父页自己的探针按「是否最左页」决定开关，
            // 两边不抢同一个开关（否则回到非最左页后右滑会变成退出页面，而不是翻回上一页签）。
            if let owner, let top = nav.topViewController, top !== owner {
                var ancestor: UIViewController? = owner.parent
                var underTop = false
                while let current = ancestor {
                    if current === top { underTop = true; break }
                    ancestor = current.parent
                }
                guard underTop else { return }
            }
            content.isEnabled = true
        }
    }

    func makeUIView(context: Context) -> UIView {
        let view = Probe(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
