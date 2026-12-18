import SwiftUI
import UIKit
import ImageIO

/// 自定义背景的「唯一真相」（v2.4.1 重写）。
///
/// v2.4.0 是「图落盘 + `UserDefaults` 版本号当信号 + 各视图拿 `.task(id:)` 去读盘」：
/// 挑图 → 写盘 → 版本号 +1 → `@AppStorage` 通知 → 视图重跑 task → 读盘 → 赋值。
/// 这是一串隐式接力，任何一环没接上都**安静地什么都不发生**，而用户看到的就是
/// 「换了壁纸没反应」。实测也确实是这个结果。
///
/// 现在改成：图就存在这个对象里，`@Observable` 直接驱动界面。裁完赋值那一刻，
/// `AppBackground` 和设置页缩略图同时变，不经过「再读一遍磁盘」。磁盘只负责
/// 「下次启动还在」，不参与刷新。
@Observable
final class BackgroundImageStore {
    static let shared = BackgroundImageStore()

    /// 已裁切、正好是整屏比例的那张（始终与 `displayImage` 保持同步）。
    var image: UIImage?

    /// 预解码且按屏幕像素上限对齐的壁纸位图（主线程绘制零同步解码卡顿）。
    var displayImage: UIImage?

    /// 缓存好的卡片/行底填充不透明度与边框不透明度，消除全仓 `@AppStorage` 扇出订阅。
    var surfaceFillAlpha: Double = 1
    var surfaceOutlineAlpha: Double = 1
    /// 卡片水平内边距缩放系数：不透明时保持 1.0，高透明/全透明（底板隐身）时平滑收缩至 0.14，
    /// 消除「页边距 + 卡内边距」双重缩进导致的模块过窄问题。
    var cardInsetScale: CGFloat = 1
    /// 大卡片外框淡出系数：全透明时卡片边框隐身，避免贴字画框（按钮轮廓仍由 surfaceOutlineAlpha 保持）。
    var cardBorderFade: Double = 1

    /// 设置页左上角那枚 54pt 的小图。
    ///
    /// **v2.9.6**：以前缩略图直接用 `image`（长边 2400），SwiftUI 每次求值都要把整张
    /// 纹理缩到 54pt —— 设置页一滚动就一遍遍重绘全尺寸图，选了大图之后这一页会明显发顿。
    /// 现在单独缩一张 240 的，只算一次。
    var thumbnail: UIImage?

    /// 裁切前的原图。**懒加载**（v2.9.6）：以前 `init` 里就把它读出来，
    /// 于是每次启动、每次进设置页都多读一张 3000 长边的 JPEG。
    /// 它只在「调整已有背景」时才用得上，没必要为它付启动时间。
    var original: UIImage? {
        get {
            if originalLoaded { return cachedOriginal }
            originalLoaded = true
            cachedOriginal = Self.read(Self.originalURL) ?? image
            return cachedOriginal
        }
        set {
            cachedOriginal = newValue
            originalLoaded = true
        }
    }

    @ObservationIgnored private var cachedOriginal: UIImage?
    @ObservationIgnored private var originalLoaded = false

    var isOn = false

    /// **卡片 / 瓦片 / 行底的透明度**（v2.4.7 起与壁纸无关）。
    ///
    /// 0 = 卡片全实心（默认样子），1 = 卡片填充为 0、只剩一圈发丝边。
    /// 壁纸本身永远按原图铺满，不跟这个值走——用户说得很直接：
    /// 「调整透明度是模块瓦片控件这些的透明度，不是给背景也蒙上」。
    /// 键名沿用 v2.4.0 的 `customBackgroundOpacity`，老用户的 0.6 升级后照样是 60%。
    var opacity: Double = 0.6

    @ObservationIgnored private let defaults = UserDefaults.standard

    /// v2.4.4：这三个键同时是 `@AppStorage` 的刷新信号，所以不能藏在 private enum 里。
    /// `on` / `opacity` 由视图直接读；`version` 每换一次图 +1，专门用来通知
    /// 「同一张开关状态换了一张新图」——只盯 `on` 是看不出换图的。
    static let onKey = "customBackgroundOn"
    static let opacityKey = "customBackgroundOpacity"
    static let versionKey = "customBackgroundVersion"

    /// 沿用 v2.4.0 的文件名，老用户的背景图升级后照样在。
    private static var croppedURL: URL { fileURL("app-background.jpg") }
    private static var originalURL: URL { fileURL("app-background-original.jpg") }

    init() {
        isOn = defaults.bool(forKey: BackgroundImageStore.onKey)
        if let saved = defaults.object(forKey: BackgroundImageStore.opacityKey) as? Double {
            opacity = min(max(saved, 0), 1)
        }
        let decoded = Self.loadDisplayImage(from: Self.croppedURL)
        displayImage = decoded
        image = decoded
        // 缩略图直接从文件按 240 出（ImageIO 不解全图），进设置页不再为一张小图
        // 把整张 2400 的位图先解一遍。
        thumbnail = BackgroundCropper.downsample(url: Self.croppedURL, maxSide: 240)
        // 文件没了（清缓存、迁移失败）就别显示「已设置」——卡片跟着空出来。
        if displayImage == nil { isOn = false }
        syncSurfaceAlpha()
    }

    // MARK: - 改

    /// 裁完调用。`original` 传进来的是裁切前的原图，一起落盘供下次「调整」。
    func apply(cropped: UIImage, original source: UIImage?) {
        let ready = BackgroundCropper.downscale(cropped, maxSide: Self.screenMaxPixelSide)
        let prepared = ready.preparingForDisplay() ?? ready
        image = prepared
        displayImage = prepared
        thumbnail = BackgroundCropper.downscale(ready, maxSide: 240)
        Task.detached(priority: .utility) {
            Self.write(ready, to: Self.croppedURL)
        }

        if let source {
            // `source` 已经是 `handlePickerItem` 里按 3000 解过的，这里只补一次落盘。
            // **落盘放后台**：它只服务「以后再点调整」，丢了也不影响当前背景，
            // 没必要让用户点完「使用」还等一次 JPEG 编码。
            cachedOriginal = source
            Task.detached(priority: .utility) {
                Self.write(source, to: Self.originalURL)
            }
        } else if cachedOriginal == nil {
            cachedOriginal = ready
        }
        originalLoaded = true

        isOn = true
        defaults.set(true, forKey: BackgroundImageStore.onKey)
        // 从没设过背景的人第一次选图，直接给一个「看得出有变化」的默认值。
        if opacity < 0.35 { opacity = 0.6; defaults.set(opacity, forKey: BackgroundImageStore.opacityKey) }
        syncSurfaceAlpha()
        bumpVersion()
    }

    func remove() {
        try? FileManager.default.removeItem(at: Self.croppedURL)
        try? FileManager.default.removeItem(at: Self.originalURL)
        image = nil
        displayImage = nil
        thumbnail = nil
        cachedOriginal = nil
        originalLoaded = true
        isOn = false
        defaults.set(false, forKey: BackgroundImageStore.onKey)
        syncSurfaceAlpha()
        bumpVersion()
    }

    /// 滑块拖动时实时刷新 `surfaceFillAlpha` / `surfaceOutlineAlpha` 并落盘。
    func setOpacity(_ value: Double) {
        opacity = min(max(value, 0), 1)
        defaults.set(opacity, forKey: BackgroundImageStore.opacityKey)
        syncSurfaceAlpha()
    }

    private func syncSurfaceAlpha() {
        let nextFill = SurfaceAlpha.fill(on: isOn, value: opacity)
        let nextOutline = SurfaceAlpha.outline(on: isOn, value: opacity)
        let nextInsetScale: CGFloat
        if nextFill >= 0.30 {
            nextInsetScale = 1.0
        } else {
            let t = max(0, min(1, nextFill / 0.30))
            nextInsetScale = CGFloat(0.14 + 0.86 * t)
        }
        let nextBorderFade: Double
        if nextFill >= 0.15 {
            nextBorderFade = 1.0
        } else {
            nextBorderFade = max(0, min(1, nextFill / 0.15))
        }
        if surfaceFillAlpha != nextFill { surfaceFillAlpha = nextFill }
        if surfaceOutlineAlpha != nextOutline { surfaceOutlineAlpha = nextOutline }
        if cardInsetScale != nextInsetScale { cardInsetScale = nextInsetScale }
        if cardBorderFade != nextBorderFade { cardBorderFade = nextBorderFade }
    }

    /// 当前设备屏幕物理像素长边上限，用于生成刚好够清且最小内存/纹理开销的壁纸。
    private static var screenMaxPixelSide: CGFloat {
        let bounds = UIScreen.main.nativeBounds
        let longest = max(bounds.width, bounds.height)
        if longest <= 0 { return 2400 }
        return min(max(longest, 1200), 2800)
    }

    /// 同步从磁盘通过 ImageIO 按屏幕分辨率降采样并预解码位图，避免首次切页或 push 卡顿。
    private static func loadDisplayImage(from url: URL) -> UIImage? {
        guard let downsampled = BackgroundCropper.downsample(url: url, maxSide: screenMaxPixelSide) else {
            return nil
        }
        return downsampled.preparingForDisplay() ?? downsampled
    }

    /// 换图 / 删图都 +1。只盯 `on` 的话，「同一状态换一张图」是看不出来的。
    private func bumpVersion() {
        let next = defaults.integer(forKey: BackgroundImageStore.versionKey) + 1
        defaults.set(next, forKey: BackgroundImageStore.versionKey)
    }

    // MARK: - 盘

    private static func fileURL(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
        return dir.appendingPathComponent(name)
    }

    private static func read(_ url: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    /// 写临时文件再换名：中途被杀掉也不会留下一张写了一半的图。
    private static func write(_ image: UIImage, to url: URL) {
        guard let data = image.jpegData(compressionQuality: 0.86) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(url.lastPathComponent + ".tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            // 换名失败就直写，别让用户裁完了什么都没发生。
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// 缩图与裁切。纯几何，不碰状态，方便单独对。
enum BackgroundCropper {
    /// 直接从图片文件数据里**按目标尺寸解码**（ImageIO）。
    ///
    /// **v2.9.6 新增**，专治「选了大文件要加载很久」：
    /// 以前是 `UIImage(data:)` 把整张 48MP 照片解成位图，再在主线程
    /// `UIGraphicsImageRenderer` 重绘到 3000——一步都不能省，主线程就卡在那儿。
    /// `CGImageSourceCreateThumbnailAtIndex` 直接在解码阶段按目标像素出图，
    /// 既不生成中间的全尺寸位图，也能在后台线程跑；`kCGImageSourceCreateThumbnailWithTransform`
    /// 顺带把 EXIF 方向应用好（等于内置了一个 `upright`）。
    static func downsample(data: Data, maxSide: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source, maxSide: maxSide)
    }

    /// 同上，直接从磁盘文件出（缩略图用，连 `Data` 都不用整块读进来）。
    static func downsample(url: URL, maxSide: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(from: source, maxSide: maxSide)
    }

    private static func thumbnail(from source: CGImageSource, maxSide: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxSide)),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg, scale: 1, orientation: .up)
    }

    /// 把 `UIImage` 的方向烘进像素里。
    ///
    /// 相册里带 EXIF 旋转的照片，`cgImage` 是原始朝向，直接拿它算裁切框会歪 90°。
    /// 先重绘一遍，之后所有坐标系都当正常的上下左右来算。
    static func upright(_ image: UIImage, maxSide: CGFloat = 4096) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let longest = max(size.width, size.height)
        let ratio = longest > maxSide ? maxSide / longest : 1
        let target = CGSize(width: (size.width * ratio).rounded(),
                            height: (size.height * ratio).rounded())

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// 等比缩到长边不超过 `maxSide`。已经够小就原样返回，不做无谓的重绘。
    static func downscale(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return image }

        let ratio = maxSide / longest
        let target = CGSize(width: (size.width * ratio).rounded(),
                            height: (size.height * ratio).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        // 目标尺寸已经按像素算过，别再让渲染器乘一遍屏幕倍率（3x 会变成 7200）。
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// 屏幕比例下「铺满」所需的基准缩放：短边对齐，多出来的部分溢出到框外。
    static func fillScale(image: UIImage, viewport: CGSize) -> CGFloat {
        guard image.size.width > 0, image.size.height > 0,
              viewport.width > 0, viewport.height > 0 else { return 1 }
        return max(viewport.width / image.size.width,
                   viewport.height / image.size.height)
    }

    /// 把偏移夹在「图片始终盖满视口」的范围内。
    static func clamp(_ offset: CGSize,
                      image: UIImage,
                      viewport: CGSize,
                      scale: CGFloat) -> CGSize {
        let s = fillScale(image: image, viewport: viewport) * scale
        let drawnW = image.size.width * s
        let drawnH = image.size.height * s
        let maxX = max(0, (drawnW - viewport.width) / 2)
        let maxY = max(0, (drawnH - viewport.height) / 2)
        return CGSize(width: min(max(offset.width, -maxX), maxX),
                      height: min(max(offset.height, -maxY), maxY))
    }

    /// 按视口看到的画面裁一张图出来。
    ///
    /// `scale` 是用户双指放大的倍数（相对铺满），`offset` 是拖动量（点）。
    /// 裁出来的像素正好对应「屏幕上看到的那一块」，所以背景铺回整屏时不用再裁。
    static func crop(_ image: UIImage,
                     viewport: CGSize,
                     scale: CGFloat,
                     offset: CGSize) -> UIImage? {
        guard viewport.width > 1, viewport.height > 1,
              let cg = image.cgImage, image.size.width > 0 else { return nil }

        let s = fillScale(image: image, viewport: viewport) * scale
        let drawnW = image.size.width * s
        let drawnH = image.size.height * s
        // 图片左上角在视口坐标里的位置（图片中心 = 视口中心 + 偏移）。
        let originX = viewport.width / 2 + offset.width - drawnW / 2
        let originY = viewport.height / 2 + offset.height - drawnH / 2

        // 视口那一块换算回图片自身的点坐标。
        let cropX = -originX / s
        let cropY = -originY / s
        let cropW = viewport.width / s
        let cropH = viewport.height / s

        // 图片点 → 像素。`upright` 之后 scale 已是 1，这里仍然除一次防止意外。
        let perPoint = CGFloat(cg.width) / image.size.width
        let full = CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: CGFloat(cg.height))
        let rect = CGRect(x: cropX * perPoint,
                          y: cropY * perPoint,
                          width: cropW * perPoint,
                          height: cropH * perPoint).integral.intersection(full)
        guard !rect.isEmpty, let cropped = cg.cropping(to: rect) else { return nil }

        let output = UIImage(cgImage: cropped, scale: 1, orientation: .up)
        return downscale(output, maxSide: 2400)
    }
}
