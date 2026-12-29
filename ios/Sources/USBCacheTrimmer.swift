import Foundation

/// U 盘相关本地缓存的容量上限管理（v4.3.8，后台静默，无界面入口）。
///
/// 管理的三个目录都是可再生的本地缓存：
/// - `tmp/usb-cache/`：U 盘图片 / 视频 / 文档在预览、播放、保存相册、导出前下载并解密出来的原文件；
/// - `tmp/usb-share/`：导出 / 分享时写给系统分享面板的副本；
/// - `Caches/usb-thumbs/`：U 盘图片目录的缩略图磁盘缓存（`USBThumbnailCache`）。
///
/// 三处合计超过 `limitBytes`（500 MB）时，后台按「最近使用时间」（mtime，命中缓存会刷新）
/// 从最旧的开始删，直到总量回到上限以内，并顺手清掉删空了的子目录。
/// 不碰壁纸（`Application Support/wallpapers`）等用户数据。
enum USBCacheTrimmer {
    /// 三个目录合计允许占用的上限（500 MB）。
    static let limitBytes: Int64 = 500 * 1024 * 1024

    private static let queue = DispatchQueue(label: "com.catmint.openwrtmonitor.usb-cache-trim", qos: .utility)
    private static let state = State()

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var scheduled = false
        var pendingProtect: URL?
    }

    /// 请求后台做一次清理；可随便多调，调用方不用等。
    /// - Parameter protecting: 刚写入 / 正在使用的缓存路径（单个文件或目录），清理时跳过它（及其内部），
    ///   避免把用户正在预览、播放或分享的文件删掉。
    static func scheduleTrim(protecting: URL? = nil) {
        state.lock.lock()
        if let protecting { state.pendingProtect = protecting }
        if state.scheduled {
            state.lock.unlock()
            return
        }
        state.scheduled = true
        state.lock.unlock()

        queue.async {
            state.lock.lock()
            let protect = state.pendingProtect
            state.pendingProtect = nil
            state.scheduled = false
            state.lock.unlock()
            trimNow(protecting: protect)
        }
    }

    /// 命中本地缓存时刷新 mtime，让淘汰顺序按「最近使用」而不是「最早写入」。
    static func touch(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    // MARK: - 实现

    private struct Entry {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private static func cacheDirectories() -> [URL] {
        let fm = FileManager.default
        var dirs: [URL] = [
            fm.temporaryDirectory.appendingPathComponent("usb-cache", isDirectory: true),
            fm.temporaryDirectory.appendingPathComponent("usb-share", isDirectory: true),
        ]
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            dirs.append(caches.appendingPathComponent("usb-thumbs", isDirectory: true))
        }
        return dirs
    }

    private static func trimNow(protecting: URL?) {
        let fm = FileManager.default
        let protectPrefix = protecting?.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]

        var entries: [Entry] = []
        var total: Int64 = 0
        for dir in cacheDirectories() {
            guard fm.fileExists(atPath: dir.path),
                  let enumerator = fm.enumerator(at: dir,
                                                 includingPropertiesForKeys: keys,
                                                 options: [],
                                                 errorHandler: nil) else { continue }
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else { continue }
                let size = Int64(values.fileSize ?? 0)
                guard size > 0 else { continue }
                total += size
                entries.append(Entry(url: url,
                                     size: size,
                                     modified: values.contentModificationDate ?? .distantPast))
            }
        }
        guard total > limitBytes else {
            pruneEmptyDirectories()
            return
        }

        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            if total <= limitBytes { break }
            if let protectPrefix, isInside(entry.url, protectPrefix) { continue }
            do {
                try fm.removeItem(at: entry.url)
                total -= entry.size
            } catch {
                // 已经被别处删掉的就按已释放处理；其它错误跳过，下次再试。
                if !fm.fileExists(atPath: entry.url.path) { total -= entry.size }
            }
        }
        pruneEmptyDirectories()
    }

    private static func isInside(_ url: URL, _ protectedPath: String) -> Bool {
        let path = url.standardizedFileURL.path
        let prefix = protectedPath.hasSuffix("/") ? protectedPath : protectedPath + "/"
        return path == protectedPath || path.hasPrefix(prefix)
    }

    /// 清掉删空了的 hash 子目录（`usb-cache/<hash>/`）；非空目录删不掉，直接忽略。
    private static func pruneEmptyDirectories() {
        let fm = FileManager.default
        for dir in cacheDirectories() {
            guard let children = try? fm.contentsOfDirectory(at: dir,
                                                             includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: []) else { continue }
            for child in children {
                guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                if let inside = try? fm.contentsOfDirectory(atPath: child.path), inside.isEmpty {
                    try? fm.removeItem(at: child)
                }
            }
        }
    }
}
