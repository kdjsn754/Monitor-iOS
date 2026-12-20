import SwiftUI
import UIKit
import ImageIO

/// 自定义背景的「唯一真相」（v2.4.1 重写；v4.1.6 升级为多壁纸洗牌袋随机切换）。
///
/// 图就存在这个对象里，`@Observable` 直接驱动界面。磁盘只负责持久化与冷启动加载。
/// 多张壁纸时使用「持久化洗牌袋（Shuffle Bag）+ 跨轮边界去重」：
/// - 每一轮必须把全部壁纸不重复地展示完一遍，才会开启新一轮洗牌；
/// - 开启新一轮时，严格避免队首与上一轮最后一张相同，4 张及以上时还会尽量避开最近刚展示过的几张，
///   从根本上降低连续或高频重复的概率。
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
    /// 卡片水平内边距缩放系数：不透明时保持 1.0，高透明/全透明（底板隐身）时平滑收缩至 0.50，
    /// 既消除双重缩进导致的模块偏窄，又保留约 22pt 屏幕留白避免内容过宽贴边。
    var cardInsetScale: CGFloat = 1
    /// 大卡片外框淡出系数：全透明时卡片边框隐身，避免贴字画框（按钮轮廓仍由 surfaceOutlineAlpha 保持）。
    var cardBorderFade: Double = 1

    /// 缩略图最大边像素：适配 3x Retina 屏幕 3 列网格（每格约 360×780 px），保证点对点清晰且内存轻量。
    private static let thumbnailMaxSide: CGFloat = 800

    /// 当前激活壁纸的高清缩略图。
    var thumbnail: UIImage?

    /// 多壁纸库：所有已添加壁纸的有序 ID 列表。
    var wallpaperIDs: [String] = []

    /// 当前正在展示的壁纸 ID。
    var activeWallpaperID: String?

    /// 设置页/管理页使用的缩略图缓存（按 ID 索引，240px）。
    var thumbnails: [String: UIImage] = [:]

    /// 每张壁纸识别出的推荐主题（`"light"` 或 `"dark"`），避免重复计算。
    var themeModes: [String: String] = [:]

    /// 是否根据当前壁纸明暗自动切换浅色/深色主题（默认开启）。
    var autoTheme: Bool = true

    /// 多壁纸模式下是否每次打开随机切换；`false` 表示固定使用当前壁纸。
    var randomOnLaunch: Bool = true

    /// 是否已添加多张壁纸（≥ 2 张时开启每次打开随机切换）。
    var hasMultipleWallpapers: Bool { wallpaperIDs.count > 1 }

    /// 裁切前的原图（按当前激活壁纸懒加载，供「调整」使用）。
    var original: UIImage? {
        get {
            guard let id = activeWallpaperID else { return image }
            if originalLoadedID == id { return cachedOriginal }
            originalLoadedID = id
            cachedOriginal = Self.read(Self.originalURL(for: id)) ?? image
            return cachedOriginal
        }
        set {
            cachedOriginal = newValue
            originalLoadedID = activeWallpaperID
        }
    }

    @ObservationIgnored private var cachedOriginal: UIImage?
    @ObservationIgnored private var originalLoadedID: String?
    @ObservationIgnored private var rotateToken: UInt64 = 0

    var isOn = false

    /// **卡片 / 瓦片 / 行底的透明度**（v2.4.7 起与壁纸无关）。
    /// 0 = 卡片全实心，1 = 卡片填充为 0、只剩轮廓；壁纸本身始终按原图铺满。
    var opacity: Double = 0.6

    @ObservationIgnored private let defaults = UserDefaults.standard

    static let onKey = "customBackgroundOn"
    static let opacityKey = "customBackgroundOpacity"
    static let versionKey = "customBackgroundVersion"

    private static let idsKey = "customWallpaperIDs"
    private static let activeIDKey = "customWallpaperActiveID"
    private static let bagKey = "customWallpaperShuffleBag"
    private static let recentKey = "customWallpaperRecentIDs"
    private static let autoThemeKey = "customWallpaperAutoTheme"
    private static let randomOnLaunchKey = "customWallpaperRandomOnLaunch"
    private static let themeMapKey = "customWallpaperThemeMap"
    private static let appThemeModeKey = "themeMode"

    /// 兼容老版本的单图文件路径（仅用于一次性无缝迁移）。
    private static var legacyCroppedURL: URL { fileURL("app-background.jpg") }
    private static var legacyOriginalURL: URL { fileURL("app-background-original.jpg") }

    private static var wallpapersDir: URL { fileURL("wallpapers") }
    private static func croppedURL(for id: String) -> URL {
        wallpapersDir.appendingPathComponent("\(id)-cropped.jpg")
    }
    private static func originalURL(for id: String) -> URL {
        wallpapersDir.appendingPathComponent("\(id)-original.jpg")
    }

    init() {
        isOn = defaults.bool(forKey: BackgroundImageStore.onKey)
        if let saved = defaults.object(forKey: BackgroundImageStore.opacityKey) as? Double {
            opacity = min(max(saved, 0), 1)
        }
        if defaults.object(forKey: Self.autoThemeKey) != nil {
            autoTheme = defaults.bool(forKey: Self.autoThemeKey)
        } else {
            autoTheme = true
        }
        if defaults.object(forKey: Self.randomOnLaunchKey) != nil {
            randomOnLaunch = defaults.bool(forKey: Self.randomOnLaunchKey)
        } else {
            randomOnLaunch = true
        }
        if let savedMap = defaults.dictionary(forKey: Self.themeMapKey) as? [String: String] {
            themeModes = savedMap
        }

        migrateLegacyIfNeeded()
        loadIndexFromDefaults()

        // 冷启动时若已开启背景：随机模式且有多张壁纸则按洗牌袋抽下一张，固定模式则保持上次那张。
        if isOn, !wallpaperIDs.isEmpty {
            let targetID: String
            if randomOnLaunch, wallpaperIDs.count > 1 {
                targetID = drawNextRandomID() ?? wallpaperIDs[0]
            } else {
                targetID = activeWallpaperID ?? wallpaperIDs[0]
                activeWallpaperID = targetID
                defaults.set(targetID, forKey: Self.activeIDKey)
            }
            let url = Self.croppedURL(for: targetID)
            let decoded = Self.loadDisplayImage(from: url)
            displayImage = decoded
            image = decoded
            let thumb = BackgroundCropper.downsample(url: url, maxSide: Self.thumbnailMaxSide)
            thumbnail = thumb
            if let thumb { thumbnails[targetID] = thumb }
            if let refImg = thumb ?? decoded {
                let mode = themeModes[targetID] ?? BackgroundCropper.preferredThemeMode(for: refImg)
                if themeModes[targetID] != mode {
                    themeModes[targetID] = mode
                    saveThemeMap()
                }
                applyAutoThemeIfNeeded(mode)
            }
        }

        if displayImage == nil {
            isOn = false
        }
        syncSurfaceAlpha()
    }

    // MARK: - 迁移与索引持久化

    private func migrateLegacyIfNeeded() {
        let existing = defaults.stringArray(forKey: Self.idsKey) ?? []
        guard existing.isEmpty else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: Self.legacyCroppedURL.path) else { return }

        let id = UUID().uuidString
        try? fm.createDirectory(at: Self.wallpapersDir, withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: Self.legacyCroppedURL, to: Self.croppedURL(for: id))
        } catch {
            try? fm.copyItem(at: Self.legacyCroppedURL, to: Self.croppedURL(for: id))
            try? fm.removeItem(at: Self.legacyCroppedURL)
        }
        if fm.fileExists(atPath: Self.legacyOriginalURL.path) {
            do {
                try fm.moveItem(at: Self.legacyOriginalURL, to: Self.originalURL(for: id))
            } catch {
                try? fm.copyItem(at: Self.legacyOriginalURL, to: Self.originalURL(for: id))
                try? fm.removeItem(at: Self.legacyOriginalURL)
            }
        }
        defaults.set([id], forKey: Self.idsKey)
        defaults.set(id, forKey: Self.activeIDKey)
        defaults.set([id], forKey: Self.recentKey)
        defaults.set([], forKey: Self.bagKey)
    }

    private func loadIndexFromDefaults() {
        let fm = FileManager.default
        let savedIDs = defaults.stringArray(forKey: Self.idsKey) ?? []
        // 过滤掉磁盘上已丢失的文件，避免空槽位。
        let validIDs = savedIDs.filter { fm.fileExists(atPath: Self.croppedURL(for: $0).path) }
        wallpaperIDs = validIDs
        if validIDs != savedIDs {
            defaults.set(validIDs, forKey: Self.idsKey)
        }
        let savedActive = defaults.string(forKey: Self.activeIDKey)
        if let savedActive, validIDs.contains(savedActive) {
            activeWallpaperID = savedActive
        } else {
            activeWallpaperID = validIDs.first
        }
    }

    private func saveIDs() {
        defaults.set(wallpaperIDs, forKey: Self.idsKey)
        defaults.set(activeWallpaperID, forKey: Self.activeIDKey)
    }

    private func saveThemeMap() {
        let validSet = Set(wallpaperIDs)
        let pruned = themeModes.filter { validSet.contains($0.key) }
        if pruned.count != themeModes.count { themeModes = pruned }
        defaults.set(pruned, forKey: Self.themeMapKey)
    }

    /// 切换多壁纸模式：随机（每次打开换一张）或固定（始终使用当前壁纸）。
    func setRandomOnLaunch(_ enabled: Bool) {
        randomOnLaunch = enabled
        defaults.set(enabled, forKey: Self.randomOnLaunchKey)
    }

    /// 开关「随壁纸自动切换深浅」；打开时立刻按当前壁纸应用主题。
    func setAutoTheme(_ enabled: Bool) {
        autoTheme = enabled
        defaults.set(enabled, forKey: Self.autoThemeKey)
        guard enabled, isOn, let id = activeWallpaperID else { return }
        if let cached = themeModes[id] {
            applyAutoThemeIfNeeded(cached)
        } else if let refImg = thumbnail ?? image {
            let mode = BackgroundCropper.preferredThemeMode(for: refImg)
            themeModes[id] = mode
            saveThemeMap()
            applyAutoThemeIfNeeded(mode)
        }
    }

    private func applyAutoThemeIfNeeded(_ mode: String) {
        guard autoTheme, isOn else { return }
        if defaults.string(forKey: Self.appThemeModeKey) != mode {
            defaults.set(mode, forKey: Self.appThemeModeKey)
        }
    }

    // MARK: - 洗牌袋防重算法（Shuffle Bag + Anti-Repeat）

    /// 从持久化洗牌袋中抽取下一张壁纸 ID：
    /// 1. 每轮必须走完所有壁纸才会重新洗牌；
    /// 2. 重洗时确保队首 != 当前壁纸；
    /// 3. 壁纸 ≥ 4 张时，进一步尽量避免队首落在最近展示过的 `recent` 历史里。
    private func drawNextRandomID() -> String? {
        guard !wallpaperIDs.isEmpty else { return nil }
        if wallpaperIDs.count == 1 {
            let only = wallpaperIDs[0]
            activeWallpaperID = only
            defaults.set(only, forKey: Self.activeIDKey)
            return only
        }

        let validSet = Set(wallpaperIDs)
        var bag = (defaults.stringArray(forKey: Self.bagKey) ?? []).filter { validSet.contains($0) }
        var recent = (defaults.stringArray(forKey: Self.recentKey) ?? []).filter { validSet.contains($0) }
        let current = activeWallpaperID

        // 若袋子为空，开启新一轮洗牌并做跨轮边界去重。
        if bag.isEmpty {
            bag = buildFreshShuffleBag(avoidingCurrent: current, recent: recent)
        } else if let current, bag.first == current {
            // 防御性处理：如果袋子队首恰好等于当前图，把它和后面任意一张交换。
            if let swapIdx = bag.indices.first(where: { bag[$0] != current }) {
                bag.swapAt(0, swapIdx)
            } else {
                bag = buildFreshShuffleBag(avoidingCurrent: current, recent: recent)
            }
        }

        guard !bag.isEmpty else { return wallpaperIDs.first }
        let picked = bag.removeFirst()

        // 更新最近展示历史（窗口长度随总数自适应，最多保留总数一半且不超过 count - 1）。
        recent.removeAll { $0 == picked }
        recent.append(picked)
        let recentLimit = min(wallpaperIDs.count - 1, max(1, wallpaperIDs.count / 2))
        if recent.count > recentLimit {
            recent = Array(recent.suffix(recentLimit))
        }

        activeWallpaperID = picked
        defaults.set(picked, forKey: Self.activeIDKey)
        defaults.set(bag, forKey: Self.bagKey)
        defaults.set(recent, forKey: Self.recentKey)
        return picked
    }

    private func buildFreshShuffleBag(avoidingCurrent current: String?, recent: [String]) -> [String] {
        var shuffled = wallpaperIDs.shuffled()
        guard shuffled.count >= 2 else { return shuffled }

        // 第一优先级：新一轮队首绝不等于当前正在显示的这张。
        if let current, shuffled[0] == current {
            if let swapIdx = shuffled.indices.dropFirst().first(where: { shuffled[$0] != current }) {
                shuffled.swapAt(0, swapIdx)
            }
        }

        // 第二优先级（≥ 4 张时）：如果队首落在最近刚展示过的历史里，尽量换成非 recent 的图。
        if shuffled.count >= 4 {
            let recentSet = Set(recent)
            if recentSet.contains(shuffled[0]) {
                if let betterIdx = shuffled.indices.dropFirst().first(where: { !recentSet.contains(shuffled[$0]) }) {
                    shuffled.swapAt(0, betterIdx)
                }
            }
        }
        return shuffled
    }

    // MARK: - 切图与缩略图加载

    /// 从后台重新打开 App（`manual == false`）或用户手动点「随机换」（`manual == true`）时调用。
    func rotateRandomlyAsync(manual: Bool = false) {
        guard isOn, wallpaperIDs.count > 1 else { return }
        guard manual || randomOnLaunch else { return }
        guard let nextID = drawNextRandomID() else { return }
        activateDecodedImage(for: nextID, animated: true)
    }

    /// 手动选中壁纸库里的指定壁纸（用于设置页点缩略图预览或准备调整某张）。
    func select(id: String) {
        guard wallpaperIDs.contains(id), activeWallpaperID != id else { return }
        activeWallpaperID = id
        defaults.set(id, forKey: Self.activeIDKey)
        // 从当前洗牌袋移除已手动看过的这张，避免下一次打开立刻又抽到它。
        var bag = defaults.stringArray(forKey: Self.bagKey) ?? []
        bag.removeAll { $0 == id }
        defaults.set(bag, forKey: Self.bagKey)
        var recent = defaults.stringArray(forKey: Self.recentKey) ?? []
        recent.removeAll { $0 == id }
        recent.append(id)
        let recentLimit = min(max(1, wallpaperIDs.count - 1), max(1, wallpaperIDs.count / 2))
        if recent.count > recentLimit { recent = Array(recent.suffix(recentLimit)) }
        defaults.set(recent, forKey: Self.recentKey)

        activateDecodedImage(for: id, animated: true)
    }

    private func activateDecodedImage(for id: String, animated: Bool) {
        rotateToken &+= 1
        let token = rotateToken
        let url = Self.croppedURL(for: id)
        Task.detached(priority: .userInitiated) {
            let decoded = Self.loadDisplayImage(from: url)
            let thumb = BackgroundCropper.downsample(url: url, maxSide: Self.thumbnailMaxSide)
            let detectedMode = (thumb ?? decoded).map { BackgroundCropper.preferredThemeMode(for: $0) }
            await MainActor.run { [weak self] in
                guard let self, self.rotateToken == token, let decoded else { return }
                let applyChange = {
                    self.image = decoded
                    self.displayImage = decoded
                    if let thumb {
                        self.thumbnail = thumb
                        self.thumbnails[id] = thumb
                    }
                    self.cachedOriginal = nil
                    self.originalLoadedID = nil
                }
                if animated {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        applyChange()
                    }
                } else {
                    applyChange()
                }
                if let mode = detectedMode {
                    if self.themeModes[id] != mode {
                        self.themeModes[id] = mode
                        self.saveThemeMap()
                    }
                    self.applyAutoThemeIfNeeded(mode)
                }
                self.bumpVersion()
            }
        }
    }

    /// 异步补齐设置页多图横滑栏所需的 240px 缩略图。
    func loadThumbnailsIfNeeded() {
        let missing = wallpaperIDs.filter { thumbnails[$0] == nil || themeModes[$0] == nil }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .utility) {
            var loadedThumbs: [String: UIImage] = [:]
            var loadedModes: [String: String] = [:]
            for id in missing {
                if let img = BackgroundCropper.downsample(url: Self.croppedURL(for: id), maxSide: Self.thumbnailMaxSide) {
                    loadedThumbs[id] = img
                    loadedModes[id] = BackgroundCropper.preferredThemeMode(for: img)
                }
            }
            guard !loadedThumbs.isEmpty else { return }
            let thumbsBatch = loadedThumbs
            let modesBatch = loadedModes
            await MainActor.run { [weak self] in
                guard let self else { return }
                var mapChanged = false
                for (id, img) in thumbsBatch where self.wallpaperIDs.contains(id) {
                    self.thumbnails[id] = img
                    if id == self.activeWallpaperID, self.thumbnail == nil {
                        self.thumbnail = img
                    }
                    if let m = modesBatch[id], self.themeModes[id] != m {
                        self.themeModes[id] = m
                        mapChanged = true
                    }
                }
                if mapChanged { self.saveThemeMap() }
            }
        }
    }

    // MARK: - 增 / 改 / 删

    /// 兼容旧调用：若当前已有壁纸则替换当前这张，否则新增一张。
    func apply(cropped: UIImage, original source: UIImage?) {
        if activeWallpaperID != nil {
            replaceCurrent(cropped: cropped, original: source)
        } else {
            add(cropped: cropped, original: source, activate: true)
        }
    }

    /// 添加一张新壁纸到壁纸库，可选是否立即设为当前展示。
    @discardableResult
    func add(cropped: UIImage, original source: UIImage?, activate: Bool = true) -> String {
        let id = UUID().uuidString
        let ready = BackgroundCropper.downscale(cropped, maxSide: Self.screenMaxPixelSide)
        let prepared = ready.preparingForDisplay() ?? ready
        let thumb = BackgroundCropper.downscale(ready, maxSide: Self.thumbnailMaxSide)
        let detectedMode = BackgroundCropper.preferredThemeMode(for: thumb)

        wallpaperIDs.append(id)
        thumbnails[id] = thumb
        themeModes[id] = detectedMode

        let croppedTarget = Self.croppedURL(for: id)
        let originalTarget = Self.originalURL(for: id)
        Task.detached(priority: .utility) {
            Self.write(ready, to: croppedTarget)
            if let source {
                Self.write(source, to: originalTarget)
            }
        }

        // 把新壁纸加入当前洗牌袋（如果不是马上激活，就让它能尽快在当前轮被抽到）。
        var bag = defaults.stringArray(forKey: Self.bagKey) ?? []
        if !activate {
            bag.append(id)
            bag.shuffle()
            defaults.set(bag, forKey: Self.bagKey)
        }

        if activate || activeWallpaperID == nil {
            activeWallpaperID = id
            image = prepared
            displayImage = prepared
            thumbnail = thumb
            cachedOriginal = source ?? ready
            originalLoadedID = id

            var recent = defaults.stringArray(forKey: Self.recentKey) ?? []
            recent.removeAll { $0 == id }
            recent.append(id)
            defaults.set(recent, forKey: Self.recentKey)
        }

        isOn = true
        defaults.set(true, forKey: BackgroundImageStore.onKey)
        if opacity < 0.35 {
            opacity = 0.6
            defaults.set(opacity, forKey: BackgroundImageStore.opacityKey)
        }
        saveIDs()
        saveThemeMap()
        if activeWallpaperID == id {
            applyAutoThemeIfNeeded(detectedMode)
        }
        syncSurfaceAlpha()
        bumpVersion()
        return id
    }

    /// 调整当前壁纸裁切后，原地更新当前壁纸文件与内存位图。
    func replaceCurrent(cropped: UIImage, original source: UIImage?) {
        guard let id = activeWallpaperID, wallpaperIDs.contains(id) else {
            add(cropped: cropped, original: source, activate: true)
            return
        }
        let ready = BackgroundCropper.downscale(cropped, maxSide: Self.screenMaxPixelSide)
        let prepared = ready.preparingForDisplay() ?? ready
        let thumb = BackgroundCropper.downscale(ready, maxSide: Self.thumbnailMaxSide)
        let detectedMode = BackgroundCropper.preferredThemeMode(for: thumb)

        image = prepared
        displayImage = prepared
        thumbnail = thumb
        thumbnails[id] = thumb
        themeModes[id] = detectedMode

        let croppedTarget = Self.croppedURL(for: id)
        let originalTarget = Self.originalURL(for: id)
        Task.detached(priority: .utility) {
            Self.write(ready, to: croppedTarget)
        }
        if let source {
            cachedOriginal = source
            originalLoadedID = id
            Task.detached(priority: .utility) {
                Self.write(source, to: originalTarget)
            }
        } else if cachedOriginal == nil {
            cachedOriginal = ready
            originalLoadedID = id
        }

        isOn = true
        defaults.set(true, forKey: BackgroundImageStore.onKey)
        if opacity < 0.35 {
            opacity = 0.6
            defaults.set(opacity, forKey: BackgroundImageStore.opacityKey)
        }
        saveThemeMap()
        applyAutoThemeIfNeeded(detectedMode)
        syncSurfaceAlpha()
        bumpVersion()
    }

    /// 删除指定单张壁纸；若删的是当前激活图则无缝切到下一张，若已清空则关闭背景。
    func remove(id: String) {
        guard let idx = wallpaperIDs.firstIndex(of: id) else { return }
        wallpaperIDs.remove(at: idx)
        thumbnails.removeValue(forKey: id)
        themeModes.removeValue(forKey: id)
        saveThemeMap()
        try? FileManager.default.removeItem(at: Self.croppedURL(for: id))
        try? FileManager.default.removeItem(at: Self.originalURL(for: id))

        let bag = (defaults.stringArray(forKey: Self.bagKey) ?? []).filter { $0 != id }
        defaults.set(bag, forKey: Self.bagKey)
        let recent = (defaults.stringArray(forKey: Self.recentKey) ?? []).filter { $0 != id }
        defaults.set(recent, forKey: Self.recentKey)

        if wallpaperIDs.isEmpty {
            removeAll()
            return
        }

        if activeWallpaperID == id {
            let nextID = drawNextRandomID() ?? wallpaperIDs[0]
            saveIDs()
            activateDecodedImage(for: nextID, animated: true)
        } else {
            saveIDs()
            bumpVersion()
        }
    }

    /// 清空全部壁纸并关闭自定义背景。
    func remove() {
        removeAll()
    }

    func removeAll() {
        for id in wallpaperIDs {
            try? FileManager.default.removeItem(at: Self.croppedURL(for: id))
            try? FileManager.default.removeItem(at: Self.originalURL(for: id))
        }
        try? FileManager.default.removeItem(at: Self.legacyCroppedURL)
        try? FileManager.default.removeItem(at: Self.legacyOriginalURL)
        wallpaperIDs = []
        activeWallpaperID = nil
        thumbnails = [:]
        themeModes = [:]
        image = nil
        displayImage = nil
        thumbnail = nil
        cachedOriginal = nil
        originalLoadedID = nil
        isOn = false
        defaults.set(false, forKey: BackgroundImageStore.onKey)
        defaults.set([], forKey: Self.idsKey)
        defaults.removeObject(forKey: Self.activeIDKey)
        defaults.set([], forKey: Self.bagKey)
        defaults.set([], forKey: Self.recentKey)
        defaults.removeObject(forKey: Self.themeMapKey)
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
            nextInsetScale = CGFloat(0.50 + 0.50 * t)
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
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// 缩图与裁切。纯几何，不碰状态，方便单独对。
enum BackgroundCropper {
    static func downsample(data: Data, maxSide: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source, maxSide: maxSide)
    }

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

    static func downscale(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return image }

        let ratio = maxSide / longest
        let target = CGSize(width: (size.width * ratio).rounded(),
                            height: (size.height * ratio).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    static func fillScale(image: UIImage, viewport: CGSize) -> CGFloat {
        guard image.size.width > 0, image.size.height > 0,
              viewport.width > 0, viewport.height > 0 else { return 1 }
        return max(viewport.width / image.size.width,
                   viewport.height / image.size.height)
    }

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

    /// 按屏幕宽高比居中铺满裁切，用于一次多选批量导入壁纸。
    static func centerFillCrop(_ image: UIImage, viewport: CGSize) -> UIImage {
        let safeViewport = (viewport.width > 1 && viewport.height > 1)
            ? viewport
            : CGSize(width: 390, height: 844)
        return crop(image, viewport: safeViewport, scale: 1, offset: .zero)
            ?? downscale(image, maxSide: 2400)
    }

    /// 根据壁纸感知亮度自动判断适合的界面主题：
    /// 亮壁纸（平均感知亮度 ≥ 0.55）→ `"light"`（深色文字更清晰）；
    /// 暗壁纸（平均感知亮度 < 0.55）→ `"dark"`（浅色文字更清晰）。
    static func preferredThemeMode(for image: UIImage) -> String {
        guard let cg = image.cgImage else { return "dark" }
        let width = 32
        let height = 48
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return "dark"
        }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        var weightedSum: Double = 0
        var totalWeight: Double = 0
        for y in 0..<height {
            // 卡片与文字主要落在屏幕中上部（10%~85%），给予稍高权重
            let inContentBand = y >= 5 && y <= 41
            let w: Double = inContentBand ? 1.4 : 0.8
            let rowOffset = y * bytesPerRow
            for x in 0..<width {
                let idx = rowOffset + x * bytesPerPixel
                let r = Double(pixels[idx])
                let g = Double(pixels[idx + 1])
                let b = Double(pixels[idx + 2])
                let luma = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
                weightedSum += luma * w
                totalWeight += w
            }
        }
        guard totalWeight > 0 else { return "dark" }
        let averageLuma = weightedSum / totalWeight
        return averageLuma >= 0.55 ? "light" : "dark"
    }

    static func crop(_ image: UIImage,
                     viewport: CGSize,
                     scale: CGFloat,
                     offset: CGSize) -> UIImage? {
        guard viewport.width > 1, viewport.height > 1,
              let cg = image.cgImage, image.size.width > 0 else { return nil }

        let s = fillScale(image: image, viewport: viewport) * scale
        let drawnW = image.size.width * s
        let drawnH = image.size.height * s
        let originX = viewport.width / 2 + offset.width - drawnW / 2
        let originY = viewport.height / 2 + offset.height - drawnH / 2

        let cropX = -originX / s
        let cropY = -originY / s
        let cropW = viewport.width / s
        let cropH = viewport.height / s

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
