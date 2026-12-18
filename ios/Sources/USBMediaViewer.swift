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

// MARK: - 缩放转场全屏图片查看器（对齐 SMB-IOS：照片 App 同款从缩略图长出/单指下滑缩回原格子）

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
        .onAppear {
            // 画面从格子缩放长到位后再淡入浮层（与照片 App 和 SMB-IOS 一致）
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

// MARK: - UIKit 双层 UIScrollView 分页 + 缩放器（与 SMB-IOS ZoomablePager 同架构）

private struct USBZoomablePagerView: UIViewRepresentable {
    let entries: [USBViewerEntry]
    @Binding var index: Int
    let initialThumbnail: (String) -> UIImage?
    let loadImageData: (USBViewerEntry) async throws -> Data
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.isPagingEnabled = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.alwaysBounceHorizontal = entries.count > 1
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = .clear
        scroll.delegate = context.coordinator
        context.coordinator.pagerScroll = scroll
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        scroll.alwaysBounceHorizontal = entries.count > 1
        coord.layoutPagesIfNeeded(in: scroll)
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: USBZoomablePagerView
        weak var pagerScroll: UIScrollView?
        private var pages: [Int: USBZoomPageView] = [:]
        private var lastSize: CGSize = .zero
        private var didInitialScroll = false

        init(parent: USBZoomablePagerView) {
            self.parent = parent
        }

        func layoutPagesIfNeeded(in scroll: UIScrollView) {
            let size = scroll.bounds.size
            guard size.width > 1, size.height > 1 else { return }

            let sizeChanged = abs(size.width - lastSize.width) > 0.5 || abs(size.height - lastSize.height) > 0.5
            if sizeChanged {
                lastSize = size
                scroll.contentSize = CGSize(width: size.width * CGFloat(parent.entries.count), height: size.height)
                for (i, page) in pages {
                    page.frame = CGRect(x: CGFloat(i) * size.width, y: 0, width: size.width, height: size.height)
                    page.resetZoomForLayout()
                }
                scroll.contentOffset = CGPoint(x: CGFloat(parent.index) * size.width, y: 0)
                didInitialScroll = true
            } else if !didInitialScroll {
                scroll.contentOffset = CGPoint(x: CGFloat(parent.index) * size.width, y: 0)
                didInitialScroll = true
            }

            ensureVisiblePages(around: parent.index, in: scroll, pageSize: size)
        }

        private func ensureVisiblePages(around center: Int, in scroll: UIScrollView, pageSize: CGSize) {
            let count = parent.entries.count
            guard count > 0 else { return }
            let keep = Set((max(0, center - 1)...min(count - 1, center + 1)))

            for (i, page) in pages where !keep.contains(i) {
                page.cancelLoad()
                page.removeFromSuperview()
                pages.removeValue(forKey: i)
            }

            for i in keep where pages[i] == nil {
                let entry = parent.entries[i]
                let page = USBZoomPageView(
                    frame: CGRect(x: CGFloat(i) * pageSize.width, y: 0, width: pageSize.width, height: pageSize.height)
                )
                page.onZoomingStateChange = { [weak scroll] isZooming in
                    scroll?.isScrollEnabled = !isZooming
                }
                page.onSingleTap = { [weak self] in
                    self?.parent.onSingleTap()
                }
                scroll.addSubview(page)
                pages[i] = page

                if let thumb = parent.initialThumbnail(entry.id) {
                    page.setImage(thumb, isPlaceholder: true)
                }
                page.startLoad { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.parent.loadImageData(entry)
                }
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            syncIndex(from: scrollView)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { syncIndex(from: scrollView) }
        }

        private func syncIndex(from scrollView: UIScrollView) {
            let width = scrollView.bounds.width
            guard width > 1 else { return }
            let next = min(max(0, Int(round(scrollView.contentOffset.x / width))), parent.entries.count - 1)
            if next != parent.index {
                for (i, page) in pages where i != next {
                    page.resetZoom()
                }
                parent.index = next
            }
            ensureVisiblePages(around: next, in: scrollView, pageSize: scrollView.bounds.size)
        }
    }
}

@MainActor
private final class USBZoomPageView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()
    private var loadTask: Task<Void, Never>?

    var onZoomingStateChange: ((Bool) -> Void)?
    var onSingleTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1.0
        maximumZoomScale = 6.0
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bouncesZoom = true
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        addSubview(imageView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        addSubview(spinner)

        errorLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        errorLabel.font = .systemFont(ofSize: 13)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        addSubview(errorLabel)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        errorLabel.frame = bounds.insetBy(dx: 28, dy: 40)
        if zoomScale <= 1.001 {
            imageView.frame = bounds
            contentSize = bounds.size
        } else {
            centerImageView()
        }
    }

    func setImage(_ image: UIImage, isPlaceholder: Bool) {
        imageView.image = image
        errorLabel.isHidden = true
        if !isPlaceholder {
            spinner.stopAnimating()
        }
    }

    func startLoad(_ loader: @escaping () async throws -> Data) {
        loadTask?.cancel()
        if imageView.image == nil {
            spinner.startAnimating()
        }
        loadTask = Task {
            do {
                let data = try await loader()
                guard !Task.isCancelled else { return }
                if let img = UIImage(data: data) {
                    setImage(img, isPlaceholder: false)
                } else {
                    spinner.stopAnimating()
                    errorLabel.text = "无法解码此图片"
                    errorLabel.isHidden = false
                }
            } catch is CancellationError {
                return
            } catch {
                spinner.stopAnimating()
                errorLabel.text = "加载失败：\(error.localizedDescription)"
                errorLabel.isHidden = false
            }
        }
    }

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
    }

    func resetZoom() {
        if zoomScale > 1.001 {
            setZoomScale(1.0, animated: false)
        }
    }

    func resetZoomForLayout() {
        setZoomScale(1.0, animated: false)
        imageView.frame = bounds
        contentSize = bounds.size
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > 1.05 {
            setZoomScale(1.0, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let targetScale: CGFloat = 2.6
            let w = bounds.width / targetScale
            let h = bounds.height / targetScale
            let rect = CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h)
            zoom(to: rect, animated: true)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        onZoomingStateChange?(true)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        onZoomingStateChange?(scale > 1.01)
        centerImageView()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    private func centerImageView() {
        let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
        let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(x: contentSize.width * 0.5 + offsetX, y: contentSize.height * 0.5 + offsetY)
    }
}

// MARK: - 缩放转场全屏原生视频播放器（同样支持单指下滑缩回原格子退出）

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
