import SwiftUI
import UIKit
import AVKit

// MARK: - 传参模型（供 USBFileView 启动缩放转场查看器）

struct USBViewerEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let size: Int64
    let mtime: Int64
    let encrypted: Bool
    let playbackFileName: String
}

struct USBImageViewerRequest: Identifiable {
    let id = UUID()
    let entries: [USBViewerEntry]
    let startIndex: Int
}

struct USBVideoViewerRequest: Identifiable {
    let id = UUID()
    let sourceID: String
    let url: URL
    let title: String
}

// MARK: - 移除缩放转场自带的双指捏合退出手势（保留单指下滑退出，移植自 SMB-IOS）

private struct USBPinchDismissDisabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        USBPinchGuardHost()
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        USBPinchDismissGuard.shared.attach(vc)
    }
}

private final class USBPinchGuardHost: UIViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        USBPinchDismissGuard.shared.enforce()
    }
}

@MainActor
private final class USBPinchDismissGuard: NSObject, UIGestureRecognizerDelegate {
    static let shared = USBPinchDismissGuard()

    private static let targetClassNames: Set<String> = ["_UITransformGestureRecognizer"]
    private static let pollInterval: UInt64 = 250_000_000

    private weak var host: UIViewController?
    private var pollTask: Task<Void, Never>?
    private weak var probe: UIGestureRecognizer?
    private var sweepQueued = false

    func attach(_ vc: UIViewController) {
        host = vc
        enforce()
        startPollingIfNeeded()
    }

    func enforce() {
        _ = sweep()
    }

    private func startPollingIfNeeded() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while true {
                guard let self else { return }
                guard self.host != nil else {
                    self.pollTask = nil
                    self.teardownProbe()
                    return
                }
                _ = self.sweep()
                do {
                    try await Task.sleep(nanoseconds: Self.pollInterval)
                } catch {
                    return
                }
            }
        }
    }

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        MainActor.assumeIsolated {
            self.sweep()
            guard !self.sweepQueued else { return }
            self.sweepQueued = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sweepQueued = false
                    _ = self.sweep()
                }
            }
        }
        return false
    }

    private func installProbe(on window: UIWindow) {
        if let probe, probe.view?.window === window { return }
        teardownProbe()
        let recognizer = UIGestureRecognizer(target: nil, action: nil)
        recognizer.delegate = self
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        window.addGestureRecognizer(recognizer)
        probe = recognizer
    }

    private func teardownProbe() {
        if let probe {
            probe.view?.removeGestureRecognizer(probe)
        }
        probe = nil
        sweepQueued = false
    }

    @discardableResult
    private func sweep() -> Bool {
        guard let window = resolveWindow() else { return false }
        installProbe(on: window)
        return Self.remove(from: window)
    }

    private func resolveWindow() -> UIWindow? {
        if let window = host?.view.window { return window }
        return UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
    }

    @discardableResult
    private static func remove(from view: UIView) -> Bool {
        var found = false
        if let gestures = view.gestureRecognizers {
            for gesture in gestures where isPinchDismiss(gesture) {
                view.removeGestureRecognizer(gesture)
                found = true
            }
        }
        for subview in view.subviews where remove(from: subview) {
            found = true
        }
        return found
    }

    private static func isPinchDismiss(_ gesture: UIGestureRecognizer) -> Bool {
        let name = String(describing: type(of: gesture))
        if targetClassNames.contains(name) { return true }
        return name.contains("TransformGestureRecognizer")
    }
}

// MARK: - 缩放转场全屏图片查看器（对齐 SMB-IOS）

struct USBZoomImageViewer: View {
    let entries: [USBViewerEntry]
    let startIndex: Int
    let zoomNamespace: Namespace.ID
    let initialThumbnail: (String) -> UIImage?
    let loadImageData: (USBViewerEntry) async throws -> Data
    let onShare: (USBViewerEntry, Data) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var chromeVisible = false
    @State private var chromeTouched = false
    @State private var loadedDataMap: [String: Data] = [:]
    @State private var toast: String?

    init(
        entries: [USBViewerEntry],
        startIndex: Int,
        zoomNamespace: Namespace.ID,
        initialThumbnail: @escaping (String) -> UIImage?,
        loadImageData: @escaping (USBViewerEntry) async throws -> Data,
        onShare: @escaping (USBViewerEntry, Data) -> Void
    ) {
        self.entries = entries
        self.startIndex = startIndex
        self.zoomNamespace = zoomNamespace
        self.initialThumbnail = initialThumbnail
        self.loadImageData = loadImageData
        self.onShare = onShare
        let safe = entries.isEmpty ? 0 : min(max(0, startIndex), entries.count - 1)
        _index = State(initialValue: safe)
    }

    private var currentEntry: USBViewerEntry? {
        guard index >= 0, index < entries.count else { return nil }
        return entries[index]
    }

    private var currentSourceID: String {
        currentEntry?.id ?? (entries.first?.id ?? "usb-image")
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 移除系统缩放转场自带的捏合退出识别器，保留单指下滑退出
            USBPinchDismissDisabler()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)

            GeometryReader { proxy in
                let size = CGSize(width: max(proxy.size.width, 1), height: max(proxy.size.height, 1))
                if !entries.isEmpty {
                    USBZoomablePagerView(
                        entries: entries,
                        index: $index,
                        initialThumbnail: initialThumbnail,
                        loadImageData: { entry in
                            let data = try await loadImageData(entry)
                            await MainActor.run {
                                loadedDataMap[entry.id] = data
                            }
                            return data
                        },
                        onSingleTap: { toggleChrome() }
                    )
                    .frame(width: size.width, height: size.height)
                }
            }

            if chromeVisible, let entry = currentEntry {
                chromeOverlay(for: entry)
                    .transition(.opacity)
            }

            if let toast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 34)
                }
                .transition(.opacity)
            }
        }
        .navigationTransition(.zoom(sourceID: currentSourceID, in: zoomNamespace))
        .onChange(of: index) { _, _ in
            USBPinchDismissGuard.shared.enforce()
        }
        .onAppear {
            USBPinchDismissGuard.shared.enforce()
            Task {
                try? await Task.sleep(for: .milliseconds(260))
                if !chromeTouched {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        chromeVisible = true
                    }
                }
            }
        }
    }

    private func toggleChrome() {
        chromeTouched = true
        withAnimation(.easeInOut(duration: 0.18)) {
            chromeVisible.toggle()
        }
    }

    private func closeViewer() {
        chromeVisible = false
        dismiss()
    }

    private func chromeOverlay(for entry: USBViewerEntry) -> some View {
        VStack {
            HStack(spacing: 10) {
                Button {
                    closeViewer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        Text("\(index + 1) / \(entries.count)")
                        if entry.encrypted {
                            Text("·")
                            Image(systemName: "lock.open.fill")
                                .font(.system(size: 9.5))
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.78))
                }

                Spacer(minLength: 8)

                if let data = loadedDataMap[entry.id] {
                    Button {
                        if let img = UIImage(data: data) {
                            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                            showToast("已保存到系统相册")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Button {
                        onShare(entry, data)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            Spacer()
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) { toast = text }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if toast == text {
                withAnimation(.easeInOut(duration: 0.18)) { toast = nil }
            }
        }
    }
}

// MARK: - UIKit 双层 UIScrollView 分页 + 精确缩放居中（完全对齐 SMB-IOS PhotoPageView）

private struct USBZoomablePagerView: UIViewRepresentable {
    let entries: [USBViewerEntry]
    @Binding var index: Int
    let initialThumbnail: (String) -> UIImage?
    let loadImageData: (USBViewerEntry) async throws -> Data
    let onSingleTap: () -> Void

    func makeUIView(context: Context) -> USBPagerHostView {
        let view = USBPagerHostView()
        view.configure(
            entries: entries,
            initialThumbnail: initialThumbnail,
            loadImageData: loadImageData
        )
        view.prepare(startAt: index)
        return view
    }

    func updateUIView(_ uiView: USBPagerHostView, context: Context) {
        uiView.configure(
            entries: entries,
            initialThumbnail: initialThumbnail,
            loadImageData: loadImageData
        )
        uiView.onSingleTap = onSingleTap
        uiView.onPageChanged = { page in
            if index != page { index = page }
        }
        uiView.applyExternalIndex(index)
    }
}

@MainActor
private final class USBPagerHostView: UIView, UIScrollViewDelegate {
    private let pager = UIScrollView()
    private var pages: [Int: USBPhotoPageView] = [:]

    private var entries: [USBViewerEntry] = []
    private var initialThumbnail: ((String) -> UIImage?)?
    private var loadImageData: ((USBViewerEntry) async throws -> Data)?

    var onPageChanged: ((Int) -> Void)?
    var onSingleTap: (() -> Void)?

    private(set) var currentIndex = 0
    private var laidOutSize: CGSize = .zero
    private var prepared = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false

        pager.backgroundColor = .clear
        pager.isPagingEnabled = true
        pager.showsHorizontalScrollIndicator = false
        pager.showsVerticalScrollIndicator = false
        pager.alwaysBounceHorizontal = false
        pager.alwaysBounceVertical = false
        pager.isDirectionalLockEnabled = true
        pager.contentInsetAdjustmentBehavior = .never
        pager.delaysContentTouches = false
        pager.canCancelContentTouches = true
        pager.scrollsToTop = false
        pager.delegate = self
        addSubview(pager)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(
        entries: [USBViewerEntry],
        initialThumbnail: @escaping (String) -> UIImage?,
        loadImageData: @escaping (USBViewerEntry) async throws -> Data
    ) {
        self.entries = entries
        self.initialThumbnail = initialThumbnail
        self.loadImageData = loadImageData
    }

    func prepare(startAt index: Int) {
        guard !prepared else { return }
        prepared = true
        guard !entries.isEmpty else { return }
        currentIndex = min(max(0, index), entries.count - 1)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 1, size.height > 1, !entries.isEmpty else { return }

        if size != laidOutSize {
            let resized = laidOutSize != .zero
            laidOutSize = size
            pager.frame = bounds
            pager.contentSize = CGSize(width: size.width * CGFloat(entries.count), height: size.height)
            for (i, page) in pages {
                page.frame = CGRect(x: CGFloat(i) * size.width, y: 0, width: size.width, height: size.height)
                if resized { page.resetZoomForResize() }
            }
            pager.setContentOffset(CGPoint(x: CGFloat(currentIndex) * size.width, y: 0), animated: false)
        }
        ensurePages(around: currentIndex)
    }

    private func ensurePages(around page: Int) {
        guard !entries.isEmpty, laidOutSize.width > 1 else { return }

        let first = max(0, page - 1)
        let last = min(entries.count - 1, page + 1)
        if first <= last {
            for i in first...last where pages[i] == nil {
                let entry = entries[i]
                let view = USBPhotoPageView(
                    entry: entry,
                    placeholder: initialThumbnail?(entry.id),
                    loader: { [weak self] in
                        guard let self, let fn = self.loadImageData else { throw CancellationError() }
                        return try await fn(entry)
                    }
                )
                view.frame = CGRect(x: CGFloat(i) * laidOutSize.width, y: 0, width: laidOutSize.width, height: laidOutSize.height)
                view.onTap = { [weak self] in self?.onSingleTap?() }
                view.onZoomBegin = { [weak self] in
                    self?.pager.isScrollEnabled = false
                }
                view.onZoomEnd = { [weak self] zoomed in
                    self?.pager.isScrollEnabled = !zoomed
                }
                pager.addSubview(view)
                pages[i] = view
            }
        }

        let stale = pages.keys.filter { abs($0 - page) > 3 }
        for i in stale {
            guard let p = pages.removeValue(forKey: i) else { continue }
            p.tearDown()
            p.removeFromSuperview()
        }
    }

    func applyExternalIndex(_ external: Int) {
        guard prepared, entries.indices.contains(external),
              external != currentIndex,
              !pager.isTracking, !pager.isDragging, !pager.isDecelerating else { return }
        currentIndex = external
        ensurePages(around: external)
        pager.setContentOffset(CGPoint(x: CGFloat(external) * laidOutSize.width, y: 0), animated: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === pager, laidOutSize.width > 1, !entries.isEmpty else { return }
        let raw = Int((scrollView.contentOffset.x / laidOutSize.width).rounded())
        let page = min(max(0, raw), entries.count - 1)
        guard page != currentIndex else { return }
        currentIndex = page
        ensurePages(around: page)
        onPageChanged?(page)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settlePage() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        settlePage()
    }

    private func settlePage() {
        for (i, page) in pages where i != currentIndex {
            page.resetZoom()
        }
        pager.isScrollEnabled = true
    }
}

private final class USBZoomScrollView: UIScrollView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, zoomScale <= 1.001 {
            let reachable = CGSize(
                width: contentSize.width + contentInset.left + contentInset.right,
                height: contentSize.height + contentInset.top + contentInset.bottom
            )
            if reachable.width <= bounds.width + 0.5, reachable.height <= bounds.height + 0.5 {
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

@MainActor
private final class USBPhotoPageView: UIView, UIScrollViewDelegate {
    private let scrollView = USBZoomScrollView()
    private let zoomView = UIView()
    private let placeholderView = UIImageView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let failureView = UILabel()

    private let entry: USBViewerEntry
    private let loader: () async throws -> Data
    private var loadTask: Task<Void, Never>?
    private var laidOutSize: CGSize = .zero

    var onTap: (() -> Void)?
    var onZoomBegin: (() -> Void)?
    var onZoomEnd: ((Bool) -> Void)?

    init(entry: USBViewerEntry, placeholder: UIImage?, loader: @escaping () async throws -> Data) {
        self.entry = entry
        self.loader = loader
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true

        zoomView.backgroundColor = .clear
        placeholderView.contentMode = .scaleAspectFit
        placeholderView.backgroundColor = .clear
        placeholderView.isOpaque = false
        placeholderView.image = placeholder

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.alpha = 0

        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.bouncesZoom = true
        scrollView.bounces = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delaysContentTouches = false

        addSubview(scrollView)
        scrollView.addSubview(zoomView)
        zoomView.addSubview(placeholderView)
        zoomView.addSubview(imageView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        addSubview(spinner)

        failureView.text = "图片加载失败"
        failureView.textColor = UIColor.white.withAlphaComponent(0.75)
        failureView.font = .preferredFont(forTextStyle: .footnote)
        failureView.textAlignment = .center
        failureView.isHidden = true
        addSubview(failureView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        startLoading()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        let resized = laidOutSize != .zero && laidOutSize != bounds.size
        laidOutSize = bounds.size
        scrollView.frame = bounds
        if resized {
            scrollView.zoomScale = 1
            scrollView.contentInset = .zero
        }
        layoutContentIfPossible()
        centerContent()
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        failureView.frame = CGRect(x: 24, y: bounds.midY - 12, width: bounds.width - 48, height: 24)
    }

    private var displayedImageSize: CGSize? {
        (imageView.image ?? placeholderView.image)?.size
    }

    /// 关键：zoomView 尺寸严格等于图片 aspectFit 后的实际尺寸，原点固定 (0,0)，居中全由 contentInset 负责。
    private func layoutContentIfPossible() {
        guard scrollView.zoomScale <= 1.001 else { return }
        let container = scrollView.bounds.size
        guard container.width > 1, container.height > 1 else { return }

        var fitted = container
        if let size = displayedImageSize, size.width > 1, size.height > 1 {
            let factor = min(container.width / size.width, container.height / size.height)
            fitted = CGSize(width: max(1, size.width * factor), height: max(1, size.height * factor))
        }
        zoomView.transform = .identity
        zoomView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        placeholderView.frame = zoomView.bounds
        imageView.frame = zoomView.bounds
    }

    private func centerContent() {
        let scale = scrollView.zoomScale
        let scaled = CGSize(
            width: zoomView.bounds.width * scale,
            height: zoomView.bounds.height * scale
        )
        let slackX = max(0, (scrollView.bounds.width - scaled.width) / 2)
        let slackY = max(0, (scrollView.bounds.height - scaled.height) / 2)
        let inset = UIEdgeInsets(top: slackY, left: slackX, bottom: slackY, right: slackX)
        if scrollView.contentInset != inset {
            scrollView.contentInset = inset
        }
    }

    private func startLoading() {
        if placeholderView.image == nil {
            spinner.startAnimating()
        }
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await self.loader()
                guard !Task.isCancelled else { return }
                let decoded = await Task.detached(priority: .userInitiated) {
                    UIImage(data: data)
                }.value
                guard !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                if let img = decoded {
                    self.imageView.image = img
                    self.layoutContentIfPossible()
                    self.centerContent()
                    UIView.animate(withDuration: 0.16) {
                        self.imageView.alpha = 1
                    }
                } else {
                    self.failureView.isHidden = false
                }
            } catch is CancellationError {
                return
            } catch {
                self.spinner.stopAnimating()
                if self.placeholderView.image == nil {
                    self.failureView.isHidden = false
                }
            }
        }
    }

    func tearDown() {
        loadTask?.cancel()
        loadTask = nil
    }

    func resetZoom() {
        if scrollView.zoomScale > 1.001 {
            scrollView.setZoomScale(1, animated: false)
            layoutContentIfPossible()
            centerContent()
        }
    }

    func resetZoomForResize() {
        scrollView.setZoomScale(1, animated: false)
        scrollView.contentInset = .zero
        layoutContentIfPossible()
        centerContent()
    }

    @objc private func handleSingleTap() {
        onTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1, animated: true)
            return
        }
        let point = gesture.location(in: zoomView)
        let target: CGFloat = 2.5
        let w = max(1, scrollView.bounds.width / target)
        let h = max(1, scrollView.bounds.height / target)
        let rect = CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h)
        scrollView.zoom(to: rect, animated: true)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        zoomView
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        onZoomBegin?()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        centerContent()
        onZoomEnd?(scale > 1.01)
    }
}

// MARK: - 缩放转场全屏原生视频播放器（保留单指下滑缩回原格子退出）

struct USBZoomVideoViewer: View {
    let request: USBVideoViewerRequest
    let zoomNamespace: Namespace.ID
    let onShare: (URL, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var chromeVisible = false
    @State private var toast: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            USBPinchDismissDisabler()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)

            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            }

            if chromeVisible {
                VStack {
                    HStack(spacing: 10) {
                        Button {
                            chromeVisible = false
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        Text(request.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: 8)

                        Button {
                            UISaveVideoAtPathToSavedPhotosAlbum(request.url.path, nil, nil, nil)
                            withAnimation { toast = "视频已保存到系统相册" }
                            Task {
                                try? await Task.sleep(for: .seconds(1.8))
                                withAnimation { toast = nil }
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        Button {
                            onShare(request.url, request.title)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    Spacer()
                }
                .transition(.opacity)
            }

            if let toast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 40)
                }
                .transition(.opacity)
            }
        }
        .navigationTransition(.zoom(sourceID: request.sourceID, in: zoomNamespace))
        .onAppear {
            USBPinchDismissGuard.shared.enforce()
            let p = AVPlayer(url: request.url)
            player = p
            p.play()
            Task {
                try? await Task.sleep(for: .milliseconds(260))
                withAnimation(.easeInOut(duration: 0.2)) {
                    chromeVisible = true
                }
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
