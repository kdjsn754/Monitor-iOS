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

// MARK: - 分页二级页最左页右滑返回桥接（v4.2.8）

extension View {
    /// 挂在带 `TabView(.page)` 的二级页内容容器上：
    /// 1. 保证屏幕左边缘原生右滑返回手势不被分页滚动吞掉；
    /// 2. 当处于最左边页签（`isAtLeading == true`）时，在页面任意位置向右滑即可返回上级页面。
    func pagedLeadingBack(isAtLeading: Bool) -> some View {
        background(PagedLeadingBackBridge(isAtLeading: isAtLeading))
    }
}

struct PagedLeadingBackBridge: UIViewRepresentable {
    let isAtLeading: Bool

    func makeUIView(context: Context) -> UIView {
        let view = PagedLeadingBackProbeView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.isAtLeading = isAtLeading
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let probe = uiView as? PagedLeadingBackProbeView else { return }
        probe.isAtLeading = isAtLeading
        probe.attachIfNeeded()
    }
}

private final class PagedLeadingBackProbeView: UIView, UIGestureRecognizerDelegate {
    var isAtLeading: Bool = true

    private weak var attachedScroll: UIScrollView?
    private weak var cachedNav: UINavigationController?
    private var backPan: UIPanGestureRecognizer?
    private var didPopInGesture = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detach()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.attachIfNeeded()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attachIfNeeded()
    }

    deinit {
        detach()
    }

    func attachIfNeeded() {
        guard window != nil else { return }
        if cachedNav == nil {
            cachedNav = findNavigationController()
        }
        if attachedScroll == nil {
            attachedScroll = findPagingScrollView()
            if let scroll = attachedScroll {
                if let pop = cachedNav?.interactivePopGestureRecognizer {
                    scroll.panGestureRecognizer.require(toFail: pop)
                }
                let pan = UIPanGestureRecognizer(target: self, action: #selector(handleBackPan(_:)))
                pan.cancelsTouchesInView = false
                pan.delegate = self
                scroll.addGestureRecognizer(pan)
                backPan = pan
            }
        }
    }

    private func detach() {
        if let pan = backPan, let scroll = attachedScroll {
            scroll.removeGestureRecognizer(pan)
        }
        backPan = nil
        attachedScroll = nil
        cachedNav = nil
    }

    @objc private func handleBackPan(_ pan: UIPanGestureRecognizer) {
        guard isAtLeading else { return }
        guard let view = pan.view else { return }

        switch pan.state {
        case .began:
            didPopInGesture = false
        case .changed:
            guard !didPopInGesture else { return }
            let t = pan.translation(in: view)
            if t.x > 115, abs(t.x) > abs(t.y) * 1.5 {
                triggerPop()
            }
        case .ended:
            guard !didPopInGesture else { return }
            let t = pan.translation(in: view)
            let v = pan.velocity(in: view)
            if t.x > 0, abs(t.x) > abs(t.y) * 1.35,
               (t.x > 64 || (t.x > 30 && v.x > 420)) {
                triggerPop()
            }
        default:
            didPopInGesture = false
        }
    }

    private func triggerPop() {
        guard let nav = cachedNav ?? findNavigationController(),
              nav.viewControllers.count > 1 else { return }
        didPopInGesture = true
        nav.popViewController(animated: true)
    }

    // MARK: - UIGestureRecognizerDelegate

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === backPan else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        guard isAtLeading, let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let view = pan.view else { return false }
        let v = pan.velocity(in: view)
        // 只在向右水平滑动时启动，避免干扰纵向滚动或向左翻页。
        return v.x > 0 && abs(v.x) > abs(v.y) * 1.2
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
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

    private func findPagingScrollView() -> UIScrollView? {
        guard let root = superview else { return nil }
        return searchPagingScroll(in: root, depth: 0)
    }

    private func searchPagingScroll(in view: UIView, depth: Int) -> UIScrollView? {
        guard depth < 12 else { return nil }
        if let scroll = view as? UIScrollView, scroll.isPagingEnabled {
            return scroll
        }
        for sub in view.subviews {
            if let hit = searchPagingScroll(in: sub, depth: depth + 1) {
                return hit
            }
        }
        return nil
    }
}
