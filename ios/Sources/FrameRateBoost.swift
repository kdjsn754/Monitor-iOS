import SwiftUI
import UIKit

/// 滚动期间把整屏刷新率顶到 120（v3.3.7）。
///
/// 背景：用户 2026-11-24「缓慢滑动只有 80，快速滑动有 120，我需要滑动就是 120」。
///
/// 80Hz 是 **iPhone 独有**的档位（iPad Pro 的五档里没有它），也是 Core Animation
/// 在慢速滚动时的省电选择：每帧 12.5ms，视觉上够顺，功耗还低。Apple 文档写得很死——
/// 「the system insulates the ProMotion display's actual refresh rate from your app —
/// you can't force a ProMotion display to show your content at any specific rate」，
/// 所以 App 侧只能给 hint，不能强制。
///
/// 这里给的是能给的最强 hint：滚动期间挂一个 `(120, 120, 120)` 的 `CADisplayLink`。
/// 屏幕刷新率是全局的——只要有一个 display link 在按 120 要回调，同一节拍上的
/// UIScrollView 滚动也就是 120。停止滚动后 0.2 秒内释放，不留常驻开销。
final class ScrollBoostCenter: NSObject {
    static let shared = ScrollBoostCenter()

    /// 弱引用表：页面重建时旧的滚动视图自动出表，不用手工清理。
    private let tracked = NSHashTable<UIScrollView>.weakObjects()

    /// 滚动期间占位用的 display link。它**不画任何东西**（`tick` 是空实现），
    /// 存在的意义只是让 Core Animation 手上有一个「每 8.33ms 必须回调一次」的需求。
    private var link: CADisplayLink?

    /// 滚动结束判定计时，避免反复分配新回调。
    private var polling = false
    /// 防抖窗口扫描任务，仅在页面或 Form 新挂入窗口时触发一次。
    private var pendingScanWork: DispatchWorkItem?

    /// 幂等登记一个滚动视图。
    func adopt(_ scroll: UIScrollView) {
        guard !tracked.contains(scroll) else { return }
        tracked.add(scroll)
        // 只加观察者，**绝对不碰 delegate**：UIScrollView 的 delegate 是 SwiftUI 自己在用
        // （滚动、回弹、键盘避让、`scrollTo` 定位全靠它），抢过来整片界面都会坏。
        // `addTarget` 是纯追加，不动识别逻辑、也不吞事件。
        scroll.panGestureRecognizer.addTarget(self, action: #selector(panChanged(_:)))
    }

    /// 延迟防抖扫描窗口内未登记的 `UIScrollView`（合并同帧内多次挂载，不再使用常驻定时器）。
    func scheduleScan(in window: UIWindow?) {
        guard let window else { return }
        pendingScanWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window else { return }
            self.walk(window)
        }
        pendingScanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func walk(_ view: UIView, depth: Int = 0) {
        guard depth < 64 else { return }
        if let scroll = view as? UIScrollView {
            adopt(scroll)
        }
        for sub in view.subviews {
            walk(sub, depth: depth + 1)
        }
    }

    @objc private func panChanged(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        beginIfNeeded()
    }

    private func beginIfNeeded() {
        if link == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            // ⚠️ 三个值必须都是 120，**不要**照抄 Apple 给「高冲击动画」的 (80, 120, 120)。
            //
            // `minimum` 不是「保底」而是「我接受的最低帧率」：写 80 就等于告诉系统
            // 「80 也行」，它省电时就挑 80 —— 那正是用户反馈的「缓慢滑动只有 80」。
            // 要它别低于 120，下限也得写 120。系统真给不了（过热 / 低电量）时
            // 会自己选最接近的档，不会把回调饿死；停止滚动由 `poll` 负责，
            // 不依赖这个 link 有没有回调。
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 120,
                                                            maximum: 120,
                                                            preferred: 120)
            // 必须 `.common`：`.default` 在手势跟踪期间会被 RunLoop 暂停，
            // 而慢速滚动正是「手指一直按着、慢慢往下摸」的场景。
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        guard !polling else { return }
        polling = true
        poll()
    }

    /// 空实现：这个 display link 只负责占位提频，不渲染。
    @objc private func tick() {}

    /// 用主队列轮询判断滚动结束，而不是在 `tick` 里判断。
    ///
    /// 原因：万一系统一帧回调都不给（极端省电状态），`tick` 不跑就永远停不下来，
    /// 屏幕会被一直顶在 120 白耗电。主队列延迟和 display link 无关，一定跑得到。
    private func poll() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            guard self.link != nil else {
                self.polling = false
                return
            }
            let active = self.tracked.allObjects.contains {
                $0.isDragging || $0.isDecelerating
            }
            if active {
                self.poll()
            } else {
                self.stop()
            }
        }
    }

    private func stop() {
        link?.invalidate()
        link = nil
        polling = false
    }
}

/// 挂在根视图的 `.background` 上：仅在入窗/回前台时按防抖扫描一次窗口（不再 0.6s 死循环扫视图树），
/// 普通 ScrollView 均已在 `ScrollBounceTuning.apply()` 中直接完成零遍历登记。
struct FrameRateBoostProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = ProbeView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// 挂在 `themedFormBackground()` 上，供 Form / List 二级页入窗时登记内部滚动视图。
struct FormScrollBoostRegistrar: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = FormScanView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

private final class FormScanView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window else { return }
        ScrollBoostCenter.shared.scheduleScan(in: window)
    }
}

private final class ProbeView: UIView {
    private var observingLifecycle = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopLifecycleObservers()
            return
        }
        startLifecycleObservers()
        ScrollBoostCenter.shared.scheduleScan(in: window)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func startLifecycleObservers() {
        guard !observingLifecycle else { return }
        observingLifecycle = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    private func stopLifecycleObservers() {
        guard observingLifecycle else { return }
        observingLifecycle = false
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleWillEnterForeground() {
        ScrollBoostCenter.shared.scheduleScan(in: window)
    }
}
