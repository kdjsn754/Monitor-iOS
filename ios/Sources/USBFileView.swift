import SwiftUI
import UIKit
import PhotosUI
import QuickLook
import CryptoKit
import CommonCrypto
import Security
import ImageIO
import UniformTypeIdentifiers

// MARK: - 数据模型与分类

private enum USBFileKind: Hashable {
    case folder
    case image
    case video
    case audio
    case document
    case archive
    case other

    static func detect(name: String, isDir: Bool, agwExt: String? = nil) -> USBFileKind {
        if isDir { return .folder }
        let rawExt = (agwExt?.isEmpty == false ? agwExt! : (name as NSString).pathExtension).lowercased()
        switch rawExt {
        case "jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "heif", "tiff", "tif", "avif":
            return .image
        case "mp4", "mov", "m4v", "webm", "mkv", "avi", "ogv", "ts", "flv":
            return .video
        case "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus":
            return .audio
        case "pdf", "txt", "md", "json", "yaml", "yml", "xml", "csv", "log", "conf", "sh", "doc", "docx", "xls", "xlsx", "ppt", "pptx":
            return .document
        case "zip", "tar", "gz", "tgz", "7z", "rar", "xz", "ipk", "ipa", "apk":
            return .archive
        default:
            return .other
        }
    }

    var iconName: String {
        switch self {
        case .folder:   return "folder.fill"
        case .image:    return "photo.fill"
        case .video:    return "film.fill"
        case .audio:    return "music.note"
        case .document: return "doc.text.fill"
        case .archive:  return "archivebox.fill"
        case .other:    return "doc.fill"
        }
    }

    var tint: Color {
        switch self {
        case .folder:   return .blue
        case .image:    return Color(red: 0.14, green: 0.62, blue: 0.94)
        case .video:    return Color(red: 0.56, green: 0.34, blue: 0.94)
        case .audio:    return Color(red: 0.94, green: 0.32, blue: 0.52)
        case .document: return Color(red: 0.16, green: 0.68, blue: 0.54)
        case .archive:  return Color(red: 0.92, green: 0.56, blue: 0.14)
        case .other:    return .secondary
        }
    }

    var label: String {
        switch self {
        case .folder:   return "文件夹"
        case .image:    return "图片"
        case .video:    return "视频"
        case .audio:    return "音频"
        case .document: return "文档"
        case .archive:  return "压缩包"
        case .other:    return "文件"
        }
    }
}

private struct USBFileItem: Identifiable, Hashable {
    let name: String
    let isDir: Bool
    let size: Int64
    let mtime: Int64
    let encrypted: Bool
    let agwExt: String

    var id: String { (isDir ? "d/" : "f/") + name }
    var kind: USBFileKind { USBFileKind.detect(name: name, isDir: isDir, agwExt: agwExt) }

    /// 解密后的有效展示扩展名（优先 AGW1 容器头里记录的真实扩展名）。
    var effectiveExtension: String {
        if !agwExt.isEmpty { return agwExt.lowercased() }
        return (name as NSString).pathExtension.lowercased()
    }

    /// 如果文件名没有扩展名但 AGW1 头带有扩展名，补上扩展名以供 AVPlayer / QuickLook 识别。
    var playbackFileName: String {
        let curExt = (name as NSString).pathExtension.lowercased()
        if curExt.isEmpty, !agwExt.isEmpty {
            return "\(name).\(agwExt.lowercased())"
        }
        return name
    }

    static func isSystemNoise(_ name: String) -> Bool {
        name == "System Volume Information"
            || name == "$RECYCLE.BIN"
            || name == ".Trashes"
            || name == ".Spotlight-V100"
            || name == ".fseventsd"
            || name.hasPrefix("._")
    }
}

private enum USBViewMode: String, CaseIterable {
    case grid
    case list
}

private enum USBSortKey: String, CaseIterable {
    case name
    case date
    case size
    case kind

    var title: String {
        switch self {
        case .name: return "按名称"
        case .date: return "按时间"
        case .size: return "按大小"
        case .kind: return "按类型"
        }
    }
}

// MARK: - AGW1 自动识别加解密引擎（100% 兼容 wallcrypt.sh / usb.sh）

private enum USBAGW1Crypto {
    static let magic = Data("AGW1".utf8)
    static let headerSize = 32

    /// 推导 32 字节 AES-256 密钥：sha256("argon-usb-v1|<硬件指纹>")
    static func deriveKey(fingerprint: String) -> Data? {
        let fp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fp.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data("argon-usb-v1|\(fp)".utf8))
        return Data(digest)
    }

    /// 判断数据是否以 AGW1 魔数开头。
    static func isAGW1(_ data: Data) -> Bool {
        data.count >= headerSize && data.prefix(4) == magic
    }

    /// 内存解密：如果是 AGW1 自动解密并返回明文；否则原样返回（自动判断）。
    static func decryptDataIfNeeded(_ data: Data, key: Data?) throws -> (data: Data, wasEncrypted: Bool, ext: String?) {
        guard isAGW1(data) else {
            return (data, false, nil)
        }
        guard let key, key.count == 32 else {
            throw AppError.message("无法计算路由器解密密钥（未获取到硬件指纹）")
        }
        let extLen = Int(data[7])
        let rawExt = String(data: data[8..<12], encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ext = extLen > 0 ? String(rawExt.prefix(extLen)).lowercased() : rawExt.lowercased()
        let iv = Data(data[16..<32])
        let cipher = Data(data[32...])
        let plain = try aes256CTR(cipher, key: key, iv: iv, encrypt: false)
        return (plain, true, ext.isEmpty ? nil : ext)
    }

    /// 流式文件解密（恒定 64KB 内存，适合大视频/高清图片）：
    /// 自动读取头 32 字节判断是否为 AGW1；明文文件直接移动/原样返回，密文分块流式解密落盘。
    static func decryptFileIfNeeded(source: URL, destination: URL, key: Data?) throws -> (wasEncrypted: Bool, ext: String?) {
        let inHandle = try FileHandle(forReadingFrom: source)
        defer { try? inHandle.close() }

        let header = try inHandle.read(upToCount: headerSize) ?? Data()
        guard header.count == headerSize, header.prefix(4) == magic else {
            // 明文：直接移动/覆盖到目标路径
            if source != destination {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try? FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: source, to: destination)
            }
            return (false, nil)
        }

        guard let key, key.count == 32 else {
            throw AppError.message("无法计算路由器解密密钥（未获取到硬件指纹）")
        }

        let extLen = Int(header[7])
        let rawExt = String(data: header[8..<12], encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ext = extLen > 0 ? String(rawExt.prefix(extLen)).lowercased() : rawExt.lowercased()
        let iv = Data(header[16..<32])

        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let cryptor else {
            throw AppError.message("初始化 AES-256-CTR 解密器失败（\(createStatus)）")
        }
        defer { CCCryptorRelease(cryptor) }

        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destination)
        defer { try? outHandle.close() }

        var outBuffer = [UInt8](repeating: 0, count: 64 * 1024 + kCCBlockSizeAES128)
        while let chunk = try inHandle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            var moved = 0
            let status = chunk.withUnsafeBytes { inPtr in
                outBuffer.withUnsafeMutableBytes { outPtr in
                    CCCryptorUpdate(
                        cryptor,
                        inPtr.baseAddress,
                        chunk.count,
                        outPtr.baseAddress,
                        outPtr.count,
                        &moved
                    )
                }
            }
            guard status == kCCSuccess else {
                throw AppError.message("流式解密失败（\(status)）")
            }
            if moved > 0 {
                try outHandle.write(contentsOf: Data(bytes: outBuffer, count: moved))
            }
        }
        return (true, ext.isEmpty ? nil : ext)
    }

    /// 封装为标准 AGW1 容器（仅对受支持的媒体类型加密，其他原样返回）。
    static func encryptData(_ plain: Data, ext: String, key: Data) throws -> Data {
        let cleanExt = ext.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var ivBytes = [UInt8](repeating: 0, count: 16)
        let rndStatus = SecRandomCopyBytes(kSecRandomDefault, ivBytes.count, &ivBytes)
        guard rndStatus == errSecSuccess else {
            throw AppError.message("生成随机 IV 失败")
        }
        let iv = Data(ivBytes)
        let cipher = try aes256CTR(plain, key: key, iv: iv, encrypt: true)

        var header = Data()
        header.reserveCapacity(headerSize)
        header.append(magic)                                         // 0..3: "AGW1"
        header.append(contentsOf: [1, 0, 0])                         // 4..6: ver=1, flags=0, pad=0
        let extBytes = Array(cleanExt.utf8.prefix(4))
        header.append(UInt8(extBytes.count))                         // 7: extLen
        for i in 0..<4 {
            header.append(i < extBytes.count ? extBytes[i] : 0x20)   // 8..11: ext 右侧补空格
        }
        header.append(contentsOf: [0, 0, 0, 0])                      // 12..15: reserved
        header.append(iv)                                            // 16..31: IV

        var result = Data(capacity: header.count + cipher.count)
        result.append(header)
        result.append(cipher)
        return result
    }

    private static func aes256CTR(_ input: Data, key: Data, iv: Data, encrypt: Bool) throws -> Data {
        var cryptor: CCCryptorRef?
        let op = encrypt ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt)
        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    op,
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard status == kCCSuccess, let cryptor else {
            throw AppError.message("AES-256-CTR 初始化失败（\(status)）")
        }
        defer { CCCryptorRelease(cryptor) }

        var output = Data(count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let updateStatus = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(
                    cryptor,
                    inPtr.baseAddress,
                    input.count,
                    outPtr.baseAddress,
                    outPtr.count,
                    &moved
                )
            }
        }
        guard updateStatus == kCCSuccess else {
            throw AppError.message("AES-256-CTR 加解密失败（\(updateStatus)）")
        }
        output.count = moved
        return output
    }
}

// MARK: - 缩略图内存 + 磁盘二级缓存

@MainActor
private final class USBThumbnailCache {
    static let shared = USBThumbnailCache()
    private let memory = NSCache<NSString, UIImage>()
    private let diskDir: URL

    private init() {
        memory.countLimit = 240
        memory.totalCostLimit = 64 * 1024 * 1024
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        diskDir = caches.appendingPathComponent("usb-thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    private func diskURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return diskDir.appendingPathComponent(hex + ".jpg")
    }

    func image(forKey key: String) -> UIImage? {
        if let hit = memory.object(forKey: key as NSString) {
            return hit
        }
        let url = diskURL(forKey: key)
        if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
            USBCacheTrimmer.touch(url)
            let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
            memory.setObject(img, forKey: key as NSString, cost: cost)
            return img
        }
        return nil
    }

    func set(_ image: UIImage, forKey key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memory.setObject(image, forKey: key as NSString, cost: cost)
        let url = diskURL(forKey: key)
        Task.detached(priority: .utility) {
            if let jpeg = image.jpegData(compressionQuality: 0.78) {
                try? jpeg.write(to: url, options: .atomic)
            }
        }
    }

    func clearDisk() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: diskDir)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    /// 使用 ImageIO 高效下采样，避免把原图 4K 位图直接解码进内存。
    nonisolated static func downsample(_ data: Data, maxPixelSize: CGFloat = 340) -> UIImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }
}

// MARK: - 传输任务进度浮层模型

private struct USBTransferState: Equatable {
    let title: String
    let fileName: String
    var transferred: Int64
    var total: Int64
    var stage: String

    var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1.0, max(0.0, Double(transferred) / Double(total)))
    }
}

// MARK: - 主页面：U 盘文件管理（彻底重构）

struct USBFileView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// 当前页面代表的目录路径（根目录为空数组，每进一层子目录 push 一个新的 USBFileView，
    /// 从而让 iOS 屏幕左边缘右滑返回与左上角返回按钮原生支持一层一层逐级退回）。
    private let path: [String]

    // 目录与存储状态
    @State private var mount: String
    @State private var fingerprint: String
    @State private var dfTotalBytes: Int64
    @State private var dfUsedBytes: Int64
    @State private var dfAvailBytes: Int64
    @State private var items: [USBFileItem] = []
    @State private var pushedFolder: String?

    init(
        path: [String] = [],
        initialMount: String = "",
        initialFingerprint: String = "",
        initialTotalBytes: Int64 = 0,
        initialUsedBytes: Int64 = 0,
        initialAvailBytes: Int64 = 0
    ) {
        self.path = path
        _mount = State(initialValue: initialMount)
        _fingerprint = State(initialValue: initialFingerprint)
        _dfTotalBytes = State(initialValue: initialTotalBytes)
        _dfUsedBytes = State(initialValue: initialUsedBytes)
        _dfAvailBytes = State(initialValue: initialAvailBytes)
    }

    // 加载与筛选排序
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var searchText = ""
    @State private var showSearchBar = false
    @AppStorage("usbViewMode") private var viewModeRaw: String = USBViewMode.grid.rawValue
    @AppStorage("usbSortKey") private var sortKeyRaw: String = USBSortKey.name.rawValue
    @AppStorage("usbSortAscending") private var sortAscending: Bool = true
    @AppStorage("usbEncryptOnUpload") private var encryptOnUpload: Bool = true

    // 多选模式
    @State private var selecting = false
    @State private var selectedIDs: Set<String> = []

    // 缩略图缓存版本触发器
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var loadingThumbKey: String?
    @State private var thumbnailTask: Task<Void, Never>?

    // 传输进度与媒体缩放转场查看状态
    @Namespace private var mediaZoomNamespace
    @State private var transfer: USBTransferState?
    @State private var imageViewerRequest: USBImageViewerRequest?
    @State private var videoViewerRequest: USBVideoViewerRequest?
    @State private var previewPayload: USBPreviewPayload?

    // 弹窗与上传
    @State private var pendingDeleteItems: [USBFileItem] = []
    @State private var renameTarget: USBFileItem?
    @State private var renameText = ""
    @State private var showNewFolder = false
    @State private var newFolderText = ""
    @State private var showPhotoPicker = false
    @State private var pickedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var detailTarget: USBFileItem?
    @State private var toastText: String?

    private var viewMode: USBViewMode {
        USBViewMode(rawValue: viewModeRaw) ?? .grid
    }

    private var sortKey: USBSortKey {
        USBSortKey(rawValue: sortKeyRaw) ?? .name
    }

    private var cryptoKey: Data? {
        USBAGW1Crypto.deriveKey(fingerprint: fingerprint)
    }

    private var relPath: String { path.joined(separator: "/") }
    private var absDir: String {
        guard !mount.isEmpty else { return "" }
        return relPath.isEmpty ? mount : mount + "/" + relPath
    }

    private var displayedItems: [USBFileItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = q.isEmpty
            ? items
            : items.filter { $0.name.localizedCaseInsensitiveContains(q) }
        return filtered.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            let asc: Bool
            switch sortKey {
            case .name:
                asc = a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .date:
                asc = a.mtime == b.mtime
                    ? a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                    : a.mtime < b.mtime
            case .size:
                asc = a.size == b.size
                    ? a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                    : a.size < b.size
            case .kind:
                if a.kind == b.kind {
                    asc = a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                } else {
                    asc = a.kind.label < b.kind.label
                }
            }
            return sortAscending ? asc : !asc
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                compactHeaderCard

                if let loadError {
                    WifiErrorNote(text: loadError) {
                        self.loadError = nil
                        Task { await loadDirectory() }
                    }
                }

                if let actionError {
                    WifiErrorNote(text: actionError) { self.actionError = nil }
                }

                if loading {
                    USBFileSkeleton(isGrid: viewMode == .grid)
                } else if displayedItems.isEmpty {
                    emptyStateCard
                } else if viewMode == .grid {
                    gridSection
                } else {
                    listSection
                }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, 8)
            .padding(.bottom, selecting ? 92 : UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle(path.last ?? "U 盘文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar { toolbarItems }
        .onAppear {
            model.pushSecondarySuspend()
        }
        .onDisappear {
            thumbnailTask?.cancel()
            thumbnailTask = nil
            model.popSecondarySuspend()
        }
        .navigationDestination(item: $pushedFolder) { folder in
            USBFileView(
                path: path + [folder],
                initialMount: mount,
                initialFingerprint: fingerprint,
                initialTotalBytes: dfTotalBytes,
                initialUsedBytes: dfUsedBytes,
                initialAvailBytes: dfAvailBytes
            )
        }
        .task {
            guard !hasLoaded else { return }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, !hasLoaded else { return }
            await loadDirectory()
        }
        // 图片缩放转场全屏查看器（对齐 SMB-IOS：从缩略图长出、单指下滑缩回原格子）
        .fullScreenCover(item: $imageViewerRequest) { req in
            USBZoomImageViewer(
                entries: req.entries,
                startIndex: req.startIndex,
                zoomNamespace: mediaZoomNamespace,
                initialThumbnail: { entryID in
                    if let hit = items.first(where: { $0.id == entryID }) {
                        return thumbnails[thumbnailCacheKey(for: hit)]
                    }
                    return nil
                },
                loadImageData: { entry in
                    try await loadDecryptedImageData(for: entry)
                },
                onShare: { entry, data in
                    shareRawData(data, fileName: entry.playbackFileName, subject: entry.name)
                }
            )
        }
        // 视频缩放转场全屏播放器（单指下滑缩回视频格子退出）
        .fullScreenCover(item: $videoViewerRequest) { req in
            USBZoomVideoViewer(
                request: req,
                zoomNamespace: mediaZoomNamespace,
                onShare: { url, title in
                    USBSharePresenter.present([url], subject: title)
                }
            )
        }
        // 其他文档/音频使用交互式 .sheet 承载原生 QLPreviewController
        .sheet(item: $previewPayload) { payload in
            USBNativeQuickLookSheet(url: payload.url, title: payload.title)
                .ignoresSafeArea()
                .presentationDragIndicator(.visible)
        }
        // 相册选图/视频上传
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $pickedPhotoItems,
            maxSelectionCount: 10,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: pickedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            let batch = newItems
            pickedPhotoItems = []
            Task { await uploadPickedPhotos(batch) }
        }
        // 系统文件选择器上传
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { await uploadImportedFiles(urls) }
            case .failure(let err):
                actionError = "选择文件失败：\(err.localizedDescription)"
            }
        }
        // 底部多选操作栏
        .overlay(alignment: .bottom) {
            if selecting {
                batchActionBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // 传输进度 HUD
        .overlay {
            if let transfer {
                USBTransferOverlay(state: transfer)
            }
        }
        // 确认删除 / 重命名 / 新建文件夹 / 文件详情
        .overlay { deleteOverlay }
        .overlay { renameOverlay }
        .overlay { newFolderOverlay }
        .overlay { detailOverlay }
        .overlay(alignment: .bottom) { toastBanner }
        .animation(.easeInOut(duration: 0.2), value: selecting)
        .animation(.easeInOut(duration: 0.2), value: toastText != nil)
    }

    // MARK: - 导航栏工具条

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if selecting {
                    Button(selectedIDs.count == displayedItems.count ? "取消全选" : "全选") {
                        if selectedIDs.count == displayedItems.count {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(displayedItems.map(\.id))
                        }
                    }
                    .font(.system(size: 14, weight: .medium))
                    .navBarTint()

                    Button("完成") {
                        selecting = false
                        selectedIDs.removeAll()
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .navBarTint()
                } else {
                    // 位置始终保留（未挂载/加载中仅禁用），避免挂载点回读后按钮才出现导致导航栏胶囊重排跳动
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showSearchBar.toggle()
                            if !showSearchBar { searchText = "" }
                        }
                    } label: {
                        Image(systemName: showSearchBar ? "xmark.circle" : "magnifyingglass")
                    }
                    .navBarTint()
                    .disabled(mount.isEmpty)

                    // 列表 / 网格切换
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            viewModeRaw = (viewMode == .grid ? USBViewMode.list : .grid).rawValue
                        }
                    } label: {
                        Image(systemName: viewMode == .grid ? "list.bullet" : "square.grid.2x2")
                    }
                    .navBarTint()

                    // 更多操作菜单（上传、新建、排序、多选、刷新）
                    Menu {
                        if !mount.isEmpty {
                            Section("添加到当前目录") {
                                Button {
                                    showPhotoPicker = true
                                } label: {
                                    Label("从相册上传照片/视频", systemImage: "photo.badge.plus")
                                }
                                Button {
                                    showFileImporter = true
                                } label: {
                                    Label("从“文件”上传", systemImage: "doc.badge.plus")
                                }
                                Button {
                                    newFolderText = ""
                                    showNewFolder = true
                                } label: {
                                    Label("新建文件夹", systemImage: "folder.badge.plus")
                                }
                            }

                            Section("上传加密选项") {
                                Button {
                                    encryptOnUpload.toggle()
                                    showToast(encryptOnUpload ? "上传图片/视频时自动 AGW1 加密" : "上传将保持明文")
                                } label: {
                                    Label(
                                        encryptOnUpload ? "媒体上传加密：已开启 (AGW1)" : "媒体上传加密：关闭（明文）",
                                        systemImage: encryptOnUpload ? "lock.fill" : "lock.open"
                                    )
                                }
                            }
                        }

                        Section("排序方式") {
                            ForEach(USBSortKey.allCases, id: \.self) { key in
                                Button {
                                    if sortKey == key {
                                        sortAscending.toggle()
                                    } else {
                                        sortKeyRaw = key.rawValue
                                        sortAscending = (key == .name || key == .kind)
                                    }
                                } label: {
                                    HStack {
                                        Text(key.title)
                                        if sortKey == key {
                                            Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                                        }
                                    }
                                }
                            }
                        }

                        Section {
                            if !displayedItems.isEmpty {
                                Button {
                                    selecting = true
                                    selectedIDs.removeAll()
                                } label: {
                                    Label("多选管理", systemImage: "checkmark.circle")
                                }
                            }
                            Button {
                                Task { await loadDirectory(clearThumbCache: true, silent: true) }
                            } label: {
                                Label("刷新目录", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .navBarTint()
            }
        }
    }

    // MARK: - 顶部紧凑一体化头部卡（遵循全 App .cardSurface() 风格，自动右滚面包屑）

    private var compactHeaderCard: some View {
        let total = max(dfTotalBytes, 1)
        let ratio = min(1.0, max(0.0, Double(dfUsedBytes) / Double(total)))

        return VStack(spacing: 10) {
            VStack(spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.blue)

                    if mount.isEmpty {
                        Text("未检测到 U 盘")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(USBFormat.bytes(dfUsedBytes))
                                .font(.system(size: 15, weight: .semibold))
                                .monospacedDigit()
                            Text("/ \(USBFormat.bytes(dfTotalBytes))")
                                .font(UI.label())
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Text("可用 \(USBFormat.bytes(dfAvailBytes)) · \(items.count) 项")
                            .font(UI.label())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if !mount.isEmpty {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.10))
                            Capsule()
                                .fill(ratio > 0.88 ? Color.orange : Color.blue)
                                .frame(width: max(5, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 5)
                }
            }

            if !mount.isEmpty {
                CardRule()

                // 占满整行的横向面包屑，切换目录自动滚到末尾避免截断
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            HStack(spacing: 4) {
                                Image(systemName: "internaldrive")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text("根目录")
                                    .font(.system(size: 12.5, weight: path.isEmpty ? .semibold : .medium))
                            }
                            .foregroundStyle(path.isEmpty ? .blue : .secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(path.isEmpty ? Color.blue.opacity(0.14) : Color.primary.opacity(0.07))
                            )

                            ForEach(Array(path.enumerated()), id: \.offset) { idx, seg in
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)

                                let isLast = idx == path.count - 1
                                Text(seg)
                                    .font(.system(size: 12.5, weight: isLast ? .semibold : .medium))
                                    .foregroundStyle(isLast ? .blue : .secondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule()
                                            .fill(isLast ? Color.blue.opacity(0.14) : Color.primary.opacity(0.07))
                                    )
                            }

                            Color.clear.frame(width: 2, height: 1).id("USB_CRUMB_END")
                        }
                    }
                    .onAppear {
                        proxy.scrollTo("USB_CRUMB_END", anchor: .trailing)
                    }
                }

                if showSearchBar {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                        TextField("搜索当前目录文件…", text: $searchText)
                            .font(.system(size: 13.5))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if !searchText.isEmpty {
                            Button { searchText = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
                    .transition(.opacity)
                }
            }
        }
        .cardSurface(horizontal: 14, top: 12, bottom: 12)
    }

    // MARK: - 网格视图（紧凑相册卡片，遵循全 App 视觉风格）

    private var gridSection: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(displayedItems) { item in
                let isSelected = selectedIDs.contains(item.id)
                let thumbKey = thumbnailCacheKey(for: item)
                let thumb = thumbnails[thumbKey]
                let isLoadingThumb = (loadingThumbKey == thumbKey)

                ZStack(alignment: .bottom) {
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .overlay {
                            if let thumb {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .scaledToFill()
                                    .transition(.opacity)
                            } else {
                                ZStack {
                                    Rectangle().fill(Color.primary.opacity(0.06))
                                    Image(systemName: item.kind.iconName)
                                        .font(.system(size: item.isDir ? 32 : 25, weight: .medium))
                                        .foregroundStyle(item.kind.tint)
                                        .offset(y: -10)
                                }
                            }
                        }
                        .clipped()

                    if item.kind == .video {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.white, Color.black.opacity(0.45))
                            .shadow(radius: 4)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            .offset(y: -10)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(item.isDir ? "文件夹" : USBFormat.bytes(item.size))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 7)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
                    .background(
                        LinearGradient(
                            colors: [.clear, Color.black.opacity(0.68)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    HStack(spacing: 4) {
                        if isLoadingThumb {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                                .padding(4)
                                .background(Circle().fill(Color.black.opacity(0.48)))
                        }
                        if item.encrypted {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 3.5)
                                .background(Capsule().fill(Color.black.opacity(0.55)))
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)

                    if selecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(isSelected ? .blue : .white.opacity(0.92))
                            .shadow(color: .black.opacity(0.4), radius: 2)
                            .padding(6)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color.blue : Color(.separator).opacity(0.35),
                            lineWidth: isSelected ? 2.2 : 0.6
                        )
                }
                .matchedTransitionSource(id: item.id, in: mediaZoomNamespace) { source in
                    source.clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .contentShape(Rectangle())
                .onTapGesture { handleTap(item) }
                .contextMenu { itemContextMenu(for: item) }
            }
        }
        .cardSurface(horizontal: 10, top: 10, bottom: 10)
    }

    // MARK: - 列表视图（带缩略图、元数据与快捷菜单）

    private var listSection: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(displayedItems.enumerated()), id: \.element.id) { index, item in
                let isSelected = selectedIDs.contains(item.id)
                let thumb = thumbnails[thumbnailCacheKey(for: item)]

                HStack(spacing: 12) {
                    if selecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(isSelected ? .blue : .secondary)
                    }

                    // 左侧图标或真实缩略图
                    ZStack {
                        if let thumb {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 42, height: 42)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(item.kind.tint.opacity(0.14))
                                .frame(width: 42, height: 42)
                            Image(systemName: item.kind.iconName)
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(item.kind.tint)
                        }
                    }
                    .frame(width: 42, height: 42)
                    .matchedTransitionSource(id: item.id, in: mediaZoomNamespace) { source in
                        source.clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(item.name)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if item.encrypted {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.blue)
                            }
                        }
                        HStack(spacing: 6) {
                            if item.isDir {
                                Text("文件夹")
                            } else {
                                Text(USBFormat.bytes(item.size))
                                if item.mtime > 0 {
                                    Text("·")
                                    Text(USBFormat.date(item.mtime))
                                }
                                if item.encrypted {
                                    Text("·")
                                    Text("AGW1")
                                        .foregroundStyle(.blue)
                                }
                            }
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if !selecting {
                        Menu {
                            itemContextMenu(for: item)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                                .contentShape(Rectangle())
                        }
                    }
                }
                .padding(.vertical, 9)
                .contentShape(Rectangle())
                .onTapGesture {
                    handleTap(item)
                }
                .contextMenu { itemContextMenu(for: item) }

                if index < displayedItems.count - 1 {
                    CardRule(leading: selecting ? 86 : 54)
                }
            }
        }
        .cardSurface(horizontal: 14, top: 6, bottom: 6)
    }

    // MARK: - 上下文菜单

    @ViewBuilder
    private func itemContextMenu(for item: USBFileItem) -> some View {
        if item.isDir {
            Button {
                enterFolder(item.name)
            } label: {
                Label("打开文件夹", systemImage: "folder")
            }
        } else {
            Button {
                openItem(item)
            } label: {
                Label(
                    item.kind == .video ? "播放视频" : (item.kind == .image ? "全屏查看" : "预览文件"),
                    systemImage: item.kind == .video ? "play.fill" : "eye"
                )
            }
            if item.kind == .image || item.kind == .video {
                Button {
                    Task { await saveMediaToAlbum(item) }
                } label: {
                    Label("保存到系统相册", systemImage: "square.and.arrow.down")
                }
            }
            Button {
                Task { await shareItems([item]) }
            } label: {
                Label("导出 / 分享（自动解密）", systemImage: "square.and.arrow.up")
            }
            Button {
                detailTarget = item
            } label: {
                Label("文件详情", systemImage: "info.circle")
            }
        }

        Divider()

        Button {
            renameTarget = item
            renameText = item.name
        } label: {
            Label("重命名", systemImage: "pencil")
        }

        Button(role: .destructive) {
            pendingDeleteItems = [item]
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    // MARK: - 空状态卡

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            Image(systemName: mount.isEmpty ? "externaldrive.badge.xmark" : (searchText.isEmpty ? "folder" : "magnifyingglass"))
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.tertiary)
            Text(mount.isEmpty
                 ? "未检测到 U 盘"
                 : (searchText.isEmpty ? "此文件夹为空" : "没有匹配「\(searchText)」的文件"))
                .font(.system(size: 15, weight: .semibold))
            Text(mount.isEmpty
                 ? "请将 U 盘或移动硬盘插入路由器后点击刷新。"
                 : (searchText.isEmpty ? "可以点击下方按钮上传照片/视频或新建文件夹。" : "换个关键词试试，或清空搜索框。"))
                .font(UI.label())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if !mount.isEmpty, searchText.isEmpty {
                HStack(spacing: 10) {
                    if !path.isEmpty {
                        Button {
                            dismiss()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("返回上一级")
                                    .font(.system(size: 13.5, weight: .medium))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Color.primary.opacity(0.09)))
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        showPhotoPicker = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "photo.badge.plus")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("上传媒体")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.blue))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .cardSurface(horizontal: 20, top: 36, bottom: 36)
    }

    // MARK: - 底部多选批量操作栏

    private var batchActionBar: some View {
        let selected = displayedItems.filter { selectedIDs.contains($0.id) }
        let downloadable = selected.filter { !$0.isDir }
        return HStack(spacing: 10) {
            Text("已选 \(selected.count) 项")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer()
            Button {
                Task { await shareItems(downloadable) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                    Text("导出")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.primary.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .disabled(downloadable.isEmpty)
            .opacity(downloadable.isEmpty ? 0.45 : 1)

            Button {
                pendingDeleteItems = selected
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                    Text("删除")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.red))
            }
            .buttonStyle(.plain)
            .disabled(selected.isEmpty)
            .opacity(selected.isEmpty ? 0.45 : 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7)
        }
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    // MARK: - 弹窗集合

    @ViewBuilder
    private var deleteOverlay: some View {
        if !pendingDeleteItems.isEmpty {
            let targets = pendingDeleteItems
            let single = targets.count == 1 ? targets[0] : nil
            SheetOverlay(onDismiss: { pendingDeleteItems = [] }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(single != nil
                             ? (single!.isDir ? "删除文件夹？" : "删除文件？")
                             : "删除选中的 \(targets.count) 项？")
                            .font(.system(size: 17, weight: .semibold))
                        Text(single != nil
                             ? "将永久删除「\(single!.name)」\(single!.isDir ? "及其全部子内容" : "")，操作不可撤销。"
                             : "将永久删除这 \(targets.count) 个文件/文件夹，操作不可撤销。")
                            .font(UI.label())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { pendingDeleteItems = [] }
                        SheetOverlayButton(title: "删除", tint: .red) {
                            pendingDeleteItems = []
                            Task { await deleteItems(targets) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var renameOverlay: some View {
        if let renameTarget {
            USBTextInputOverlay(
                title: "重命名",
                placeholder: "输入新名称",
                text: $renameText,
                onCancel: { self.renameTarget = nil },
                onConfirm: {
                    let target = renameTarget
                    let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.renameTarget = nil
                    guard !newName.isEmpty, newName != target.name else { return }
                    Task { await renameItem(target, to: newName) }
                }
            )
        }
    }

    @ViewBuilder
    private var newFolderOverlay: some View {
        if showNewFolder {
            USBTextInputOverlay(
                title: "新建文件夹",
                placeholder: "文件夹名称",
                text: $newFolderText,
                onCancel: { showNewFolder = false },
                onConfirm: {
                    let name = newFolderText.trimmingCharacters(in: .whitespacesAndNewlines)
                    showNewFolder = false
                    guard !name.isEmpty else { return }
                    Task { await createFolder(named: name) }
                }
            )
        }
    }

    @ViewBuilder
    private var detailOverlay: some View {
        if let item = detailTarget {
            SheetOverlay(onDismiss: { detailTarget = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("文件详情")
                            .font(.system(size: 17, weight: .semibold))
                        VStack(spacing: 7) {
                            detailRow("名称", item.name)
                            detailRow("类型", item.kind.label + (item.effectiveExtension.isEmpty ? "" : " (.\(item.effectiveExtension))"))
                            detailRow("大小", USBFormat.bytes(item.size))
                            if item.mtime > 0 {
                                detailRow("修改时间", USBFormat.date(item.mtime))
                            }
                            detailRow("加密状态", item.encrypted ? "AGW1 加密（打开/导出时自动解密）" : "未加密（明文）")
                            detailRow("完整路径", absDir + "/" + item.name)
                        }
                    }
                    SheetOverlayButton(title: "关闭") { detailTarget = nil }
                }
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var toastBanner: some View {
        if let toastText {
            Text(toastText)
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.6) }
                .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                .padding(.bottom, selecting ? 84 : 24)
                .transition(.opacity)
        }
    }

    // MARK: - 交互分派

    private func handleTap(_ item: USBFileItem) {
        if selecting {
            if selectedIDs.contains(item.id) {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
            return
        }
        if item.isDir {
            enterFolder(item.name)
        } else {
            openItem(item)
        }
    }

    private func enterFolder(_ name: String) {
        pushedFolder = name
    }

    private func openItem(_ item: USBFileItem) {
        switch item.kind {
        case .image:
            let images = displayedItems.filter { $0.kind == .image }
            guard let startIdx = images.firstIndex(of: item) else { return }
            let entries = images.map {
                USBViewerEntry(
                    id: $0.id,
                    name: $0.name,
                    size: $0.size,
                    mtime: $0.mtime,
                    encrypted: $0.encrypted,
                    playbackFileName: $0.playbackFileName
                )
            }
            imageViewerRequest = USBImageViewerRequest(entries: entries, startIndex: startIdx)
        case .video:
            Task { await openVideo(item) }
        default:
            Task { await openQuickLook(item) }
        }
    }

    private func loadDecryptedImageData(for entry: USBViewerEntry) async throws -> Data {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-cache", isDirectory: true)
        let keySig = "\(absDir)/\(entry.name)#\(entry.size)#\(entry.mtime)"
        let hashHex = SHA256.hash(data: Data(keySig.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let itemDir = baseDir.appendingPathComponent(hashHex, isDirectory: true)
        let safeName = entry.playbackFileName.replacingOccurrences(of: "/", with: "_")
        let cachedURL = itemDir.appendingPathComponent(safeName)

        if let cached = try? Data(contentsOf: cachedURL), !cached.isEmpty {
            USBCacheTrimmer.touch(cachedURL)
            return cached
        }

        let remotePath = absDir + "/" + entry.name
        let cmd = "cat \(Self.shQuote(remotePath)) 2>/dev/null"
        let raw = try await model.executeData(cmd, timeout: 120)
        guard !raw.isEmpty else {
            throw AppError.message("图片内容为空")
        }
        let key = cryptoKey
        let plain = try await Task.detached(priority: .userInitiated) {
            let (data, _, _) = try USBAGW1Crypto.decryptDataIfNeeded(raw, key: key)
            return data
        }.value

        try? FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
        try? plain.write(to: cachedURL, options: .atomic)
        USBCacheTrimmer.scheduleTrim(protecting: itemDir)
        return plain
    }

    private func shareRawData(_ data: Data, fileName: String, subject: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-share", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName.replacingOccurrences(of: "/", with: "_"))
        try? data.write(to: url, options: .atomic)
        USBCacheTrimmer.scheduleTrim(protecting: url)
        USBSharePresenter.present([url], subject: subject)
    }

    private func openVideo(_ item: USBFileItem) async {
        actionError = nil
        do {
            let url = try await downloadAndDecryptToTemp(item, title: "正在加载视频")
            videoViewerRequest = USBVideoViewerRequest(sourceID: item.id, url: url, title: item.name)
        } catch is CancellationError {
            return
        } catch {
            actionError = "视频加载失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 路由器命令与数据读写

    private func listDirectoryCommand() -> String {
        let rel = Self.shQuote(relPath)
        return [
            "M=$(awk '$2 ~ /^\\/(mnt|tmp\\/mountd|media)\\// && $3 ~ /^(vfat|exfat|ntfs|ntfs3|fuseblk|ext2|ext3|ext4|f2fs|msdos)$/ && $4 !~ /(^|,)ro(,|$)/ {print $2}' /proc/mounts | head -1)",
            "[ -z \"$M\" ] && M=$(awk 'index($2,\"/\")==1 && $3 ~ /^(vfat|exfat|ntfs|ntfs3|fuseblk|ext2|ext3|ext4|f2fs|msdos)$/ && $4 !~ /(^|,)ro(,|$)/ {print $2}' /proc/mounts | head -1)",
            "[ -z \"$M\" ] && { echo '@@ERR@@未检测到 U 盘，请确认已插好并稍等几秒'; exit 0; }",
            "FP=''",
            "for nf in /sys/class/net/eth0/address /sys/class/net/br-lan/address /sys/class/net/eth1/address /sys/class/net/*/address; do [ -r \"$nf\" ] || continue; read -r nv < \"$nf\" 2>/dev/null; case \"$nv\" in ''|00:00:00:00:00:00) continue;; esac; FP=\"$nv\"; break; done",
            "[ -n \"$FP\" ] || read -r FP < /proc/sys/kernel/hostname 2>/dev/null",
            "echo \"@@FP@@$FP\"",
            "R=\(rel); if [ -n \"$R\" ]; then D=\"$M/$R\"; else D=\"$M\"; fi",
            "[ -d \"$D\" ] || { echo '@@ERR@@目录不存在或已移除'; exit 0; }",
            "echo \"@@MOUNT@@$M\"",
            "echo \"@@DF@@$(df -k \"$M\" | awk 'NR==2{print $2,$3,$4}')\"",
            "for f in \"$D\"/*",
            "do [ -e \"$f\" ] || continue",
            "n=${f##*/}",
            "case \"$n\" in 'System Volume Information'|'$RECYCLE.BIN'|.Trashes|.Spotlight-V100|.fseventsd|._*) continue;; esac",
            "if [ -d \"$f\" ]; then mt=$(stat -c %Y \"$f\" 2>/dev/null || echo 0); printf '@@E@@D\\t%s\\t0\\t%s\\t0\\t\\n' \"$n\" \"$mt\"",
            "else sz=$(stat -c %s \"$f\" 2>/dev/null || ls -ld \"$f\" | awk '{print $5}'); mt=$(stat -c %Y \"$f\" 2>/dev/null || echo 0)",
            "hdr=''; read -r -n 12 hdr < \"$f\" 2>/dev/null; enc=0; ext=''",
            "case \"$hdr\" in AGW1*) enc=1; ext=$(dd if=\"$f\" bs=1 skip=8 count=4 2>/dev/null | tr -d ' \\0') ;; esac",
            "printf '@@E@@F\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \"$n\" \"$sz\" \"$mt\" \"$enc\" \"$ext\"; fi",
            "done",
            "true"
        ].joined(separator: "; ")
    }

    private func loadDirectory(clearThumbCache: Bool = false, silent: Bool = false) async {
        guard model.connected else {
            loadError = "当前未连接到路由器，请检查连接后重试。"
            loading = false
            return
        }
        thumbnailTask?.cancel()
        thumbnailTask = nil
        loadingThumbKey = nil
        if clearThumbCache {
            thumbnails.removeAll()
            USBThumbnailCache.shared.clearDisk()
        }

        // 仅在首次空列表加载时展示骨架屏；已有内容时原地静默更新，彻底消除闪烁
        if !silent && items.isEmpty {
            loading = true
        }
        loadError = nil
        defer { loading = false }

        do {
            let output = try await model.execute(listDirectoryCommand(), timeout: 25)
            let parsed = Self.parseListing(output)
            if let err = parsed.error {
                mount = ""
                items = []
                loadError = err
                return
            }
            mount = parsed.mount
            if !parsed.fingerprint.isEmpty { fingerprint = parsed.fingerprint }
            dfTotalBytes = parsed.totalKB * 1024
            dfUsedBytes = parsed.usedKB * 1024
            dfAvailBytes = parsed.availKB * 1024

            // 先从内存/磁盘缓存同步预填缩略图，再赋值 items，避免先闪占位图标再跳出真图
            var preloaded = thumbnails
            let dir = parsed.mount.isEmpty ? "" : (relPath.isEmpty ? parsed.mount : parsed.mount + "/" + relPath)
            for item in parsed.items where item.kind == .image {
                let key = "\(dir)/\(item.name)#\(item.size)#\(item.mtime)"
                if preloaded[key] == nil, let cached = USBThumbnailCache.shared.image(forKey: key) {
                    preloaded[key] = cached
                }
            }
            thumbnails = preloaded
            if items != parsed.items {
                items = parsed.items
            }
            hasLoaded = true
            actionError = nil
            startThumbnailLoading()
        } catch is CancellationError {
            return
        } catch {
            loadError = "读取 U 盘失败：\(error.localizedDescription)"
        }
    }

    private func thumbnailCacheKey(for item: USBFileItem) -> String {
        "\(absDir)/\(item.name)#\(item.size)#\(item.mtime)"
    }

    /// 后台按体积从小到大加载当前目录全部图片缩略图（放宽至 80MB 并持久化本地磁盘缓存，后续打开 0ms 秒出）。
    private func startThumbnailLoading() {
        thumbnailTask?.cancel()
        loadingThumbKey = nil
        let dir = absDir
        let key = cryptoKey
        let candidates = items
            .filter { $0.kind == .image && $0.size > 0 && $0.size <= 80 * 1024 * 1024 }
            .sorted { $0.size < $1.size }
        guard !candidates.isEmpty else { return }

        thumbnailTask = Task {
            defer { loadingThumbKey = nil }
            for item in candidates {
                if Task.isCancelled { return }
                let cacheKey = "\(dir)/\(item.name)#\(item.size)#\(item.mtime)"
                if let cached = USBThumbnailCache.shared.image(forKey: cacheKey) {
                    if thumbnails[cacheKey] == nil {
                        thumbnails[cacheKey] = cached
                    }
                    continue
                }
                while transfer != nil {
                    try? await Task.sleep(for: .milliseconds(300))
                    if Task.isCancelled { return }
                }
                loadingThumbKey = cacheKey
                let filePath = dir + "/" + item.name
                let cmd = "cat \(Self.shQuote(filePath)) 2>/dev/null"
                do {
                    let raw = try await model.executeData(cmd, timeout: 60)
                    if Task.isCancelled || raw.isEmpty { continue }
                    let img: UIImage? = try await Task.detached(priority: .utility) {
                        let (plain, _, _) = try USBAGW1Crypto.decryptDataIfNeeded(raw, key: key)
                        return USBThumbnailCache.downsample(plain, maxPixelSize: 340)
                    }.value
                    if let img {
                        USBThumbnailCache.shared.set(img, forKey: cacheKey)
                        thumbnails[cacheKey] = img
                    }
                } catch {
                    continue
                }
            }
            // 本轮缩略图落盘结束后按 500 MB 上限清理一次最旧的缓存（后台静默，不阻塞界面）。
            USBCacheTrimmer.scheduleTrim()
        }
    }

    /// 流式下载并自动判断解密（AGW1 密文边解边写，明文直接落盘），支持同文件二次打开秒命中缓存。
    private func downloadAndDecryptToTemp(_ item: USBFileItem, title: String) async throws -> URL {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-cache", isDirectory: true)
        let keySig = "\(absDir)/\(item.name)#\(item.size)#\(item.mtime)"
        let hashHex = SHA256.hash(data: Data(keySig.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let itemDir = baseDir.appendingPathComponent(hashHex, isDirectory: true)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)

        let safeName = item.playbackFileName.replacingOccurrences(of: "/", with: "_")
        let finalURL = itemDir.appendingPathComponent(safeName)

        // 若本地缓存已存在非空解密文件，直接 0ms 复用
        if let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
           let sz = attrs[.size] as? Int64, sz > 0 {
            USBCacheTrimmer.touch(finalURL)
            return finalURL
        }

        let rawURL = itemDir.appendingPathComponent("raw-\(UUID().uuidString)")
        // 下载被取消 / 失败时也不留下半截 raw 文件（v4.3.8）。
        defer { try? FileManager.default.removeItem(at: rawURL) }

        transfer = USBTransferState(
            title: title,
            fileName: item.name,
            transferred: 0,
            total: item.size,
            stage: "正在从路由器传输…"
        )
        defer { transfer = nil }

        let remotePath = absDir + "/" + item.name
        let cmd = "cat \(Self.shQuote(remotePath)) 2>/dev/null"
        let written = try await model.executeToFile(cmd, destination: rawURL, timeout: 300) { bytes in
            Task { @MainActor in
                if var st = self.transfer {
                    st.transferred = bytes
                    self.transfer = st
                }
            }
        }
        guard written > 0 else {
            try? FileManager.default.removeItem(at: rawURL)
            throw AppError.message("读取到的文件内容为空")
        }

        if var st = transfer {
            st.stage = item.encrypted ? "正在自动解密 AGW1…" : "正在校验文件…"
            transfer = st
        }

        let key = cryptoKey
        let result = try await Task.detached(priority: .userInitiated) {
            try USBAGW1Crypto.decryptFileIfNeeded(source: rawURL, destination: finalURL, key: key)
        }.value
        try? FileManager.default.removeItem(at: rawURL)
        // 新文件已落盘：超过 500 MB 上限时后台从最旧的缓存删起（刚写入的目录不删）。
        USBCacheTrimmer.scheduleTrim(protecting: itemDir)

        if let realExt = result.ext, !realExt.isEmpty,
           (finalURL.pathExtension).isEmpty {
            let renamed = finalURL.appendingPathExtension(realExt)
            try? FileManager.default.removeItem(at: renamed)
            try? FileManager.default.moveItem(at: finalURL, to: renamed)
            return renamed
        }
        return finalURL
    }

    private func openQuickLook(_ item: USBFileItem) async {
        actionError = nil
        do {
            let title: String = switch item.kind {
            case .image: "正在加载图片"
            case .video: "正在加载视频"
            default: "准备预览"
            }
            let url = try await downloadAndDecryptToTemp(item, title: title)
            previewPayload = USBPreviewPayload(url: url, title: item.name)
        } catch is CancellationError {
            return
        } catch {
            actionError = "预览失败：\(error.localizedDescription)"
        }
    }

    private func saveMediaToAlbum(_ item: USBFileItem) async {
        actionError = nil
        do {
            let url = try await downloadAndDecryptToTemp(item, title: "正在下载保存")
            if item.kind == .image {
                let data = try Data(contentsOf: url)
                guard let img = UIImage(data: data) else {
                    throw AppError.message("无法解码图片格式")
                }
                UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                showToast("已保存到系统相册")
            } else if item.kind == .video {
                UISaveVideoAtPathToSavedPhotosAlbum(url.path, nil, nil, nil)
                showToast("视频已保存到系统相册")
            }
        } catch is CancellationError {
            return
        } catch {
            actionError = "保存相册失败：\(error.localizedDescription)"
        }
    }

    private func shareItems(_ targets: [USBFileItem]) async {
        guard !targets.isEmpty else { return }
        actionError = nil
        var urls: [URL] = []
        for (idx, item) in targets.enumerated() {
            do {
                let prefix = targets.count > 1 ? "正在导出 (\(idx + 1)/\(targets.count))" : "正在导出"
                let url = try await downloadAndDecryptToTemp(item, title: prefix)
                urls.append(url)
            } catch {
                actionError = "导出「\(item.name)」失败：\(error.localizedDescription)"
                break
            }
        }
        guard !urls.isEmpty else { return }
        USBSharePresenter.present(urls, subject: targets.count == 1 ? targets[0].name : "U 盘文件 (\(urls.count) 项)")
    }

    // MARK: - 上传（相册媒体 / 系统文件，可选 AGW1 加密）

    private func uploadPickedPhotos(_ pickerItems: [PhotosPickerItem]) async {
        guard !mount.isEmpty else { return }
        actionError = nil
        var okCount = 0

        for (idx, pItem) in pickerItems.enumerated() {
            do {
                guard let data = try await pItem.loadTransferable(type: Data.self), !data.isEmpty else {
                    continue
                }
                let ext = detectExtension(for: pItem, data: data)
                let stamp = Int(Date().timeIntervalSince1970)
                let name = "IMG_\(stamp)_\(idx + 1).\(ext)"
                try await uploadRawData(data, fileName: name, ext: ext, index: idx + 1, total: pickerItems.count)
                okCount += 1
            } catch {
                actionError = "上传失败：\(error.localizedDescription)"
                break
            }
        }

        if okCount > 0 {
            showToast("已上传 \(okCount) 项\(encryptOnUpload ? "（AGW1 加密）" : "")")
            await loadDirectory()
        }
    }

    private func uploadImportedFiles(_ urls: [URL]) async {
        guard !mount.isEmpty else { return }
        actionError = nil
        var okCount = 0

        for (idx, url) in urls.enumerated() {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let name = url.lastPathComponent
                let ext = url.pathExtension.lowercased()
                try await uploadRawData(data, fileName: name, ext: ext, index: idx + 1, total: urls.count)
                okCount += 1
            } catch {
                actionError = "上传「\(url.lastPathComponent)」失败：\(error.localizedDescription)"
                break
            }
        }

        if okCount > 0 {
            showToast("已上传 \(okCount) 个文件")
            await loadDirectory()
        }
    }

    private func uploadRawData(_ plain: Data, fileName: String, ext: String, index: Int, total: Int) async throws {
        let supportedMediaExts = ["jpg", "jpeg", "png", "gif", "webp", "bmp", "mp4", "webm", "m4v", "mov", "ogv"]
        let shouldEncrypt = encryptOnUpload && supportedMediaExts.contains(ext.lowercased()) && !USBAGW1Crypto.isAGW1(plain)

        let payload: Data
        if shouldEncrypt, let key = cryptoKey {
            payload = try USBAGW1Crypto.encryptData(plain, ext: ext, key: key)
        } else {
            payload = plain
        }

        let title = total > 1 ? "正在上传 (\(index)/\(total))" : "正在上传"
        transfer = USBTransferState(
            title: title,
            fileName: fileName,
            transferred: 0,
            total: Int64(payload.count),
            stage: shouldEncrypt ? "已加密为 AGW1，正在写入 U 盘…" : "正在写入 U 盘…"
        )
        defer { transfer = nil }

        let targetPath = absDir + "/" + fileName
        let tmpPath = targetPath + ".part.\(Int(Date().timeIntervalSince1970))"
        let cmd = "cat > \(Self.shQuote(tmpPath)) && mv -f \(Self.shQuote(tmpPath)) \(Self.shQuote(targetPath)) && echo OK || { rm -f \(Self.shQuote(tmpPath)); echo '@@ERR@@写入失败'; }"
        let out = try await model.executeWithStdin(cmd, input: payload, timeout: 300) { sent in
            Task { @MainActor in
                if var st = self.transfer {
                    st.transferred = sent
                    self.transfer = st
                }
            }
        }
        if out.contains("@@ERR@@") {
            throw AppError.message("路由器写入 U 盘失败，请检查剩余空间")
        }
    }

    private func detectExtension(for item: PhotosPickerItem, data: Data) -> String {
        for type in item.supportedContentTypes {
            if let ext = type.preferredFilenameExtension, !ext.isEmpty {
                return ext.lowercased()
            }
        }
        if data.count >= 4 {
            let b = [UInt8](data.prefix(4))
            if b[0] == 0x89, b[1] == 0x50 { return "png" }
            if b[0] == 0x47, b[1] == 0x49 { return "gif" }
            if b[0] == 0xFF, b[1] == 0xD8 { return "jpg" }
        }
        if data.count >= 12, String(data: data[4..<8], encoding: .ascii) == "ftyp" {
            return "mp4"
        }
        return "jpg"
    }

    // MARK: - 写操作：重命名 / 新建 / 删除

    private func renameItem(_ item: USBFileItem, to newName: String) async {
        guard USBFormat.validFileName(newName) else {
            actionError = "名称不能为空，不能包含 / 或 \\ 或以 . 开头"
            return
        }
        let oldPath = absDir + "/" + item.name
        let newPath = absDir + "/" + newName
        let cmd = "[ -e \(Self.shQuote(newPath)) ] && { echo '@@ERR@@同名文件已存在'; exit 0; }; mv \(Self.shQuote(oldPath)) \(Self.shQuote(newPath)) && echo OK || echo '@@ERR@@重命名失败'"
        await runWriteCommand(cmd, successToast: "已重命名为 \(newName)")
    }

    private func createFolder(named name: String) async {
        guard USBFormat.validFileName(name) else {
            actionError = "名称不能为空，不能包含 / 或 \\ 或以 . 开头"
            return
        }
        let target = absDir + "/" + name
        let cmd = "[ -e \(Self.shQuote(target)) ] && { echo '@@ERR@@同名文件夹已存在'; exit 0; }; mkdir -p \(Self.shQuote(target)) && echo OK || echo '@@ERR@@创建失败'"
        await runWriteCommand(cmd, successToast: "已创建文件夹「\(name)」")
    }

    private func deleteItems(_ targets: [USBFileItem]) async {
        guard !mount.isEmpty, !targets.isEmpty else { return }
        var cmds: [String] = []
        for item in targets {
            let full = absDir + "/" + item.name
            guard full.hasPrefix(mount + "/") else { continue }
            cmds.append("rm -rf \(Self.shQuote(full))")
        }
        guard !cmds.isEmpty else { return }
        let cmd = cmds.joined(separator: " && ") + " && echo OK || echo '@@ERR@@删除失败'"
        selecting = false
        selectedIDs.removeAll()
        await runWriteCommand(cmd, successToast: targets.count == 1 ? "已删除「\(targets[0].name)」" : "已删除 \(targets.count) 项")
    }

    private func runWriteCommand(_ cmd: String, successToast: String) async {
        actionError = nil
        do {
            let output = try await model.execute(cmd, timeout: 30)
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("@@ERR@@") {
                actionError = String(trimmed.dropFirst(7))
                return
            }
            showToast(successToast)
            await loadDirectory()
        } catch is CancellationError {
            return
        } catch {
            actionError = "操作失败：\(error.localizedDescription)"
        }
    }

    private func showToast(_ text: String) {
        toastText = text
        Task {
            try? await Task.sleep(for: .seconds(2.0))
            if toastText == text { toastText = nil }
        }
    }

    // MARK: - 解析与转义

    private static func parseListing(_ output: String) -> (
        items: [USBFileItem],
        mount: String,
        fingerprint: String,
        totalKB: Int64,
        usedKB: Int64,
        availKB: Int64,
        error: String?
    ) {
        var items: [USBFileItem] = []
        var mount = ""
        var fingerprint = ""
        var totalKB: Int64 = 0, usedKB: Int64 = 0, availKB: Int64 = 0
        var error: String?

        for line in output.split(separator: "\n") {
            let s = String(line)
            if s.hasPrefix("@@ERR@@") {
                error = String(s.dropFirst(7))
            } else if s.hasPrefix("@@MOUNT@@") {
                mount = String(s.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if s.hasPrefix("@@FP@@") {
                fingerprint = String(s.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if s.hasPrefix("@@DF@@") {
                let nums = String(s.dropFirst(6)).split(separator: " ").compactMap { Int64($0) }
                if nums.count >= 3 { totalKB = nums[0]; usedKB = nums[1]; availKB = nums[2] }
            } else if s.hasPrefix("@@E@@") {
                let fields = String(s.dropFirst(5)).components(separatedBy: "\t")
                guard fields.count >= 5 else { continue }
                let name = fields[1]
                guard !name.isEmpty, !USBFileItem.isSystemNoise(name) else { continue }
                let ext = fields.count >= 6 ? fields[5].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                items.append(USBFileItem(
                    name: name,
                    isDir: fields[0] == "D",
                    size: Int64(fields[2]) ?? 0,
                    mtime: Int64(fields[3]) ?? 0,
                    encrypted: fields[4] == "1",
                    agwExt: ext
                ))
            }
        }
        return (items, mount, fingerprint, totalKB, usedKB, availKB, error)
    }

    static func shQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - 交互式 Sheet 原生 QuickLook 查看器（支持手势下滑退出）

private struct USBPreviewPayload: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

private final class USBQLPreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        self.previewItemURL = url
        self.previewItemTitle = title
    }
}

private struct USBNativeQuickLookSheet: UIViewControllerRepresentable {
    let url: URL
    let title: String

    func makeUIViewController(context: Context) -> QLPreviewController {
        let vc = QLPreviewController()
        vc.dataSource = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(item: USBQLPreviewItem(url: url, title: title))
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let item: USBQLPreviewItem
        init(item: USBQLPreviewItem) { self.item = item }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            item
        }
    }
}

// MARK: - 传输进度 HUD / 输入弹窗 / 骨架屏 / 工具

private struct USBTransferOverlay: View {
    let state: USBTransferState

    var body: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state.title)
                        .font(.system(size: 15, weight: .semibold))
                }
                Text(state.fileName)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let frac = state.fraction {
                    ProgressView(value: frac)
                        .tint(.blue)
                    HStack {
                        Text(state.stage)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(USBFormat.bytes(state.transferred)) / \(USBFormat.bytes(state.total))")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(state.stage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(18)
            .frame(maxWidth: 300)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(0.24), radius: 18, y: 8)
        }
    }
}

private struct USBTextInputOverlay: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        SheetOverlay(onDismiss: onCancel) {
            SheetOverlayCard {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                TextField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                HStack(spacing: 10) {
                    SheetOverlayButton(title: "取消") { onCancel() }
                    SheetOverlayButton(title: "确定") { onConfirm() }
                }
            }
        }
    }
}

private struct USBFileSkeleton: View {
    let isGrid: Bool

    var body: some View {
        if isGrid {
            let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)
            LazyVGrid(columns: cols, spacing: 14) {
                ForEach(0..<9, id: \.self) { _ in
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                            .aspectRatio(1, contentMode: .fit)
                        SkeletonBar(width: 64, height: 10)
                    }
                }
            }
            .padding(12)
            .cardSurface()
        } else {
            VStack(spacing: 12) {
                ForEach(0..<6, id: \.self) { _ in
                    HStack(spacing: 12) {
                        SkeletonBar(width: 42, height: 42, radius: 10)
                        VStack(alignment: .leading, spacing: 6) {
                            SkeletonBar(width: 160, height: 13)
                            SkeletonBar(width: 96, height: 10)
                        }
                        Spacer()
                    }
                }
            }
            .padding(14)
            .cardSurface()
        }
    }
}

private enum USBFormat {
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    static func bytes(_ value: Int64) -> String {
        if value < 1024 { return "\(value) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var v = Double(value) / 1024
        var i = 0
        while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
        return String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, units[i])
    }

    static func date(_ timestamp: Int64) -> String {
        dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }

    static func validFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\")
    }
}

private enum USBSharePresenter {
    @MainActor
    static func present(_ urls: [URL], subject: String) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return
        }
        let vc = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        vc.setValue(subject, forKey: "subject")
        var top = root
        while let presented = top.presentedViewController { top = presented }
        top.present(vc, animated: true)
    }
}
