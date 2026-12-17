import SwiftUI
import UIKit
import QuickLook

// MARK: - 数据模型

/// U 盘里的一个条目（文件或目录）。
///
/// 字段来自路由器 shell 的结构化输出（`@@E@@<类型>\t<名称>\t<大小>\t<时间>\t<加密>`），
/// 一条命令拼完整个目录，避免每个文件跑一次 ssh。
private struct USBFileItem: Identifiable, Hashable {
    let name: String
    let isDir: Bool
    let size: Int64
    let timeText: String
    let encrypted: Bool

    var id: String { (isDir ? "d/" : "f/") + name }

    /// 系统卷信息目录，Windows 留下的，对用户没用，列目录时过滤掉。
    static func isSystemNoise(_ name: String) -> Bool {
        name == "System Volume Information" || name.hasPrefix("._")
    }
}

private enum USBViewMode: String {
    case list
    case grid
}

// MARK: - 主页面

/// U 盘文件管理页（v3.11.0）—— 从「设置 → 功能设置」进入。
///
/// 能力：浏览整块 U 盘（动态解析挂载点，不写死路径）、列表/网格切换、看大图、
/// 下载到本地（密文自动解密）、重命名、新建文件夹、删除（二次确认）。
///
/// 加密说明：U 盘上的壁纸是 AGW1 容器（AES-256-CTR，密钥由路由器 MAC 推导）。
/// App 端**不实现 AES**——下载时让路由器本地的 `wallcrypt.sh dec` 解密后回传明文，
/// 密文文件头是 `AGW1`，明文件直接透传。`USBFileView` 只认回传的字节。
///
/// 直线命令都走 `AppModel.execute()`（复用同一条 SSH 会话），文件名一律经
/// `usbShellQuote` 转义、路径限制在 U 盘挂载点内，防命令注入。
struct USBFileView: View {
    @Environment(AppModel.self) private var model

    // 目录浏览状态
    @State private var items: [USBFileItem] = []
    /// 当前相对路径（分段），根目录为空。进入 `mobile` 就是 ["glinjector-wallpaper", "mobile"]。
    @State private var path: [String] = []
    @State private var mount: String = ""
    @State private var dfTotal: Int64 = 0
    @State private var dfUsed: Int64 = 0
    @State private var dfAvail: Int64 = 0
    @State private var loading = true
    @State private var loadError: String?
    @State private var viewMode: USBViewMode = .list

    // 操作状态
    @State private var busy = false
    @State private var actionError: String?
    @State private var toastText: String?

    // 弹窗 / 确认
    @State private var previewURL: URL?          // 解密后写到临时文件的图片，交给 QuickLook
    @State private var previewName: String = ""
    @State private var pendingDelete: USBFileItem?
    @State private var renameTarget: USBFileItem?
    @State private var renameText: String = ""
    @State private var showNewFolder = false
    @State private var newFolderText: String = ""
    @State private var menuTarget: USBFileItem?

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                storageCard

                if let loadError {
                    WifiErrorNote(text: loadError) {
                        self.loadError = nil
                        Task { await load() }
                    }
                }

                if loading {
                    UsbSkeleton()
                } else if items.isEmpty {
                    emptyCard
                } else {
                    pathBar
                    if viewMode == .list {
                        listCard
                    } else {
                        gridCard
                    }
                    toolbarCard
                }

                if let actionError {
                    WifiErrorNote(text: actionError) { self.actionError = nil }
                }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("U 盘文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar { toolbarContent }
        .task {
            try? await Task.sleep(for: .milliseconds(220))
            if Task.isCancelled { return }
            await load()
        }
        // 大图预览（系统 QuickLook，能双击放大、分享）
        .sheet(isPresented: Binding(
            get: { previewURL != nil },
            set: { if !$0 { previewURL = nil } }
        )) {
            if let previewURL {
                UsbQuickLook(url: previewURL, title: previewName)
            }
        }
        // 文件条目操作菜单 / 删除 / 重命名 / 新建文件夹 / 轻提示
        .overlay { fileMenuOverlay }
        .overlay { deleteConfirmOverlay }
        .overlay { renameOverlay }
        .overlay { newFolderOverlay }
        .overlay(alignment: .bottom) { toastOverlay }
        .animation(.easeInOut(duration: 0.2), value: toastText != nil)
    }

    // MARK: - 工具栏

    private var modeIconName: String {
        if viewMode == .list { return "square.grid.2x2" }
        return "list.bullet"
    }

    private var modeActionLabel: String {
        if viewMode == .list { return "切换到网格" }
        return "切换到列表"
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            HStack(spacing: 14) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        viewMode = (viewMode == .list) ? .grid : .list
                    }
                } label: {
                    Image(systemName: modeIconName)
                }
                .navBarTint()
                .accessibilityLabel(modeActionLabel)

                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    .navBarTint()
                    .accessibilityLabel("刷新目录")
                }
            }
        }
    }

    // MARK: - 弹层

    @ViewBuilder
    private var fileMenuOverlay: some View {
        if let menuTarget {
            SheetOverlay(onDismiss: { self.menuTarget = nil }) {
                SheetOverlayCard {
                    Text(menuTarget.name)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(menuTarget.isDir
                         ? "文件夹"
                         : "\(UsbFormat.bytes(menuTarget.size)) · \(menuTarget.timeText)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    VStack(spacing: 10) {
                        if menuTarget.isDir {
                            SheetOverlayButton(title: "打开") {
                                let target = menuTarget; self.menuTarget = nil
                                path.append(target.name)
                                Task { await load() }
                            }
                        } else {
                            SheetOverlayButton(title: "查看大图") {
                                let target = menuTarget; self.menuTarget = nil
                                Task { await preview(target) }
                            }
                            SheetOverlayButton(title: "下载到本地") {
                                let target = menuTarget; self.menuTarget = nil
                                Task { await download(target) }
                            }
                        }
                        SheetOverlayButton(title: "重命名") {
                            let target = menuTarget; self.menuTarget = nil
                            renameTarget = target
                            renameText = target.name
                        }
                        SheetOverlayButton(title: "删除", tint: .red) {
                            let target = menuTarget; self.menuTarget = nil
                            pendingDelete = target
                        }
                        SheetOverlayButton(title: "取消") { self.menuTarget = nil }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var deleteConfirmOverlay: some View {
        if let pendingDelete {
            SheetOverlay(onDismiss: { self.pendingDelete = nil }) {
                SheetOverlayCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pendingDelete.isDir ? "删除这个文件夹？" : "删除这个文件？")
                            .font(.system(size: 17, weight: .semibold))
                        Text("将永久删除「\(pendingDelete.name)」\(pendingDelete.isDir ? "及其里面的所有文件" : "")，不可恢复。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        SheetOverlayButton(title: "取消") { self.pendingDelete = nil }
                        SheetOverlayButton(title: "删除", tint: .red) {
                            let target = pendingDelete; self.pendingDelete = nil
                            Task { await remove(target) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var renameOverlay: some View {
        if let renameTarget {
            UsbTextInputOverlay(
                title: "重命名",
                placeholder: "新名称",
                text: $renameText,
                onCancel: { self.renameTarget = nil },
                onConfirm: {
                    let target = renameTarget
                    let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.renameTarget = nil
                    guard !newName.isEmpty else { return }
                    Task { await rename(target, to: newName) }
                }
            )
        }
    }

    @ViewBuilder
    private var newFolderOverlay: some View {
        if showNewFolder {
            UsbTextInputOverlay(
                title: "新建文件夹",
                placeholder: "文件夹名称",
                text: $newFolderText,
                onCancel: { showNewFolder = false },
                onConfirm: {
                    let name = newFolderText.trimmingCharacters(in: .whitespacesAndNewlines)
                    showNewFolder = false
                    guard !name.isEmpty else { return }
                    Task { await makeFolder(named: name) }
                }
            )
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toastText {
            Text(toastText)
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 24)
                .transition(.opacity)
        }
    }

    // MARK: - 存储卡

    private var storageCard: some View {
        let total = dfTotal > 0 ? dfTotal : 1
        let usedFraction = min(1, max(0, Double(dfUsed) / Double(total)))
        return WifiCard(title: "U 盘存储", icon: "externaldrive.fill",
                        tint: WifiPalette.accent,
                        pill: WifiPill(text: mount.isEmpty ? "未检测到" : "已连接",
                                       tone: mount.isEmpty ? .neutral : .live)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(UsbFormat.bytes(dfUsed))
                        .font(.system(size: 20, weight: .semibold))
                        .monospacedDigit()
                    Text("/ \(UsbFormat.bytes(dfTotal))")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text("剩余 \(UsbFormat.bytes(dfAvail))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.10))
                        Capsule().fill(WifiPalette.accent)
                            .frame(width: max(4, geo.size.width * usedFraction))
                    }
                }
                .frame(height: 7)
                Text(path.isEmpty ? "根目录" : "U 盘 / " + path.joined(separator: " / "))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: - 路径面包屑（列表模式顶部的返回/当前目录）

    private var pathBar: some View {
        HStack(spacing: 8) {
            if !path.isEmpty {
                Button {
                    path.removeLast()
                    Task { await load() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                        Text("返回")
                    }
                    .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain)
                .tint(.blue)
            }
            Text(path.last ?? "U 盘根目录")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text("\(items.count) 项")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
    }

    // MARK: - 列表视图（方案 A）

    private var listCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                Button { menuTarget = item } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.isDir
                              ? "folder.fill"
                              : (UsbFormat.isImage(item.name) ? "photo" : "doc.fill"))
                            .font(.system(size: 22))
                            .foregroundStyle(item.isDir ? WifiPalette.amber : WifiPalette.accent)
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(item.isDir
                                 ? "文件夹"
                                 : "\(UsbFormat.bytes(item.size))  ·  \(item.timeText)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        if item.encrypted {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if index < items.count - 1 { CardRule(leading: 38) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: UI.cardRadius, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: UI.cardRadius, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.5)
        }
    }

    // MARK: - 网格视图（方案 B）

    private var gridCard: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)
        return LazyVGrid(columns: columns, spacing: 16) {
            ForEach(items) { item in
                Button { menuTarget = item } label: {
                    VStack(spacing: 6) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(UsbFormat.placeholderColor(for: item.name))
                            if item.isDir {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(.white.opacity(0.9))
                            } else {
                                Image(systemName: UsbFormat.isImage(item.name) ? "photo" : "doc.fill")
                                    .font(.system(size: 26))
                                    .foregroundStyle(.white.opacity(0.92))
                            }
                            if item.encrypted {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .padding(6)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                                           alignment: .topTrailing)
                            }
                        }
                        .aspectRatio(1, contentMode: .fit)
                        Text(item.name)
                            .font(.system(size: 11))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: UI.cardRadius, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        }
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(mount.isEmpty ? "未检测到 U 盘" : "这个文件夹是空的")
                .font(.system(size: 15, weight: .semibold))
            Text(mount.isEmpty
                 ? "把 U 盘插到路由器上，稍等几秒再刷新。"
                 : "可以在这里新建文件夹，或到别的目录看看。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .background {
            RoundedRectangle(cornerRadius: UI.cardRadius, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        }
    }

    // MARK: - 底部工具条

    private var toolbarCard: some View {
        HStack(spacing: 10) {
            Button { showNewFolder = true } label: {
                Label("新建文件夹", systemImage: "folder.badge.plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            Button { Task { await load() } } label: {
                Label("刷新", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - 命令构造

    /// 进入目录时拼出的路径（相对挂载点），根目录为空串。
    private var relPath: String { path.joined(separator: "/") }
    private var absDir: String { mount.isEmpty ? "" : (relPath.isEmpty ? mount : mount + "/" + relPath) }

    /// 列目录：一条命令拿到挂载点、容量和当前目录的全部条目。
    ///
    /// 用字符串数组 + `joined("; ")`（和 AppModel 的 `scheduleStatusCommand` 同一套写法），
    /// 每行是普通 Swift 字符串，转义语义明确，避开三引号里 `\"` / `\/` 的歧义。
    private func listCommand() -> String {
        let rel = USBFileView.usbShellQuote(relPath)
        return [
            "M=$(awk 'index($2,\"/\")==1 && $3 ~ /^(vfat|exfat|ntfs|ntfs3|fuseblk|ext2|ext3|ext4|f2fs|msdos)$/ && $4 !~ /(^|,)ro(,|$)/ {print $2}' /proc/mounts | head -1)",
            "[ -z \"$M\" ] && { echo '@@ERR@@未检测到 U 盘，请确认已插好并稍等几秒'; exit 0; }",
            "R=\(rel); D=\"$M/$R\"",
            "[ -d \"$D\" ] || { echo '@@ERR@@目录不存在或已移除'; exit 0; }",
            "echo \"@@MOUNT@@$M\"",
            "echo \"@@DF@@$(df -k \"$M\" | awk 'NR==2{print $2,$3,$4}')\"",
            "for f in \"$D\"/*",
            "do [ -e \"$f\" ] || continue",
            "n=${f##*/}",
            "case \"$n\" in 'System Volume Information'|._*) continue;; esac",
            "if [ -d \"$f\" ]; then printf '@@E@@D\\t%s\\t0\\t\\t0\\n' \"$n\"",
            "else s=$(ls -ld \"$f\" | awk '{print $5}'); t=$(ls -ld \"$f\" | awk '{print $6,$7,$8}')",
            "m=$(head -c 4 \"$f\" 2>/dev/null); e=0; [ \"$m\" = 'AGW1' ] && e=1",
            "printf '@@E@@F\\t%s\\t%s\\t%s\\t%s\\n' \"$n\" \"$s\" \"$t\" \"$e\"; fi",
            "done",
            "true"
        ].joined(separator: "; ")
    }

    // MARK: - 数据操作

    private func load() async {
        guard model.connected else {
            loadError = "当前未连接到路由器，请检查连接后重试。"
            loading = false
            return
        }
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            let output = try await model.execute(listCommand(), timeout: 25)
            let parsed = USBFileView.parseListing(output)
            if let err = parsed.error {
                loadError = err
                return
            }
            mount = parsed.mount
            dfTotal = parsed.total
            dfUsed = parsed.used
            dfAvail = parsed.avail
            items = parsed.items.sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            actionError = nil
        } catch is CancellationError {
            return
        } catch {
            loadError = "读取 U 盘失败：\(error.localizedDescription)"
        }
    }

    /// 下载：密文走 wallcrypt.sh dec 解密，明文直接透传，统一 base64 回传后落地到临时文件。
    private func fetchPlainData(_ item: USBFileItem, timeout: TimeInterval = 180) async throws -> Data {
        let file = absDir + "/" + item.name
        let q = USBFileView.usbShellQuote(file)
        let cmd = [
            "F=\(q)",
            "if [ \"$(head -c 4 \"$F\" 2>/dev/null)\" = 'AGW1' ]; then :",
            "if [ -x /usr/lib/glinjector/wallcrypt.sh ]; then :",
            "sh /usr/lib/glinjector/wallcrypt.sh dec \"$F\" 2>/dev/null | openssl base64 -A 2>/dev/null",
            "elif [ -x /usr/lib/argon/usb.sh ]; then :",
            "sh /usr/lib/argon/usb.sh dec \"$F\" 2>/dev/null | openssl base64 -A 2>/dev/null",
            "else echo '@@ERR@@找不到解密脚本'; fi",
            "else openssl base64 -A -in \"$F\" 2>/dev/null; fi",
            "true"
        ].joined(separator: "; ")
        let output = try await model.execute(cmd, timeout: timeout)
        let clean = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("@@ERR@@") {
            throw NSError(domain: "USBFile", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(clean.dropFirst(7))])
        }
        guard let data = Data(base64Encoded: clean, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw NSError(domain: "USBFile", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "解密后的内容为空或格式错误"])
        }
        return data
    }

    private func writeTemp(_ data: Data, named name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("usb-preview", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "_")
        let url = dir.appendingPathComponent(safe)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func preview(_ item: USBFileItem) async {
        actionError = nil
        busy = true
        defer { busy = false }
        do {
            let data = try await fetchPlainData(item)
            let url = try writeTemp(data, named: item.name)
            previewName = item.name
            previewURL = url
        } catch is CancellationError {
            return
        } catch {
            actionError = "查看失败：\(error.localizedDescription)"
        }
    }

    /// 下载到本地：写临时文件后弹系统分享面板，用户可选「存储到文件」/「共享」。
    private func download(_ item: USBFileItem) async {
        actionError = nil
        busy = true
        defer { busy = false }
        do {
            let data = try await fetchPlainData(item)
            let url = try writeTemp(data, named: item.name)
            await UsbShare.present([url], subject: item.name)
            toastText = "已就绪，可在分享面板中选择保存位置"
        } catch is CancellationError {
            return
        } catch {
            actionError = "下载失败：\(error.localizedDescription)"
        }
    }

    private func rename(_ item: USBFileItem, to newName: String) async {
        guard UsbFormat.validFileName(newName) else {
            actionError = "名称不能为空，也不能包含 / 或 \\ 或以 . 开头"
            return
        }
        let old = absDir + "/" + item.name
        let new = absDir + "/" + newName
        let cmd = "[ -e \(USBFileView.usbShellQuote(new)) ] && { echo '@@ERR@@同名文件已存在'; exit 0; }; mv \(USBFileView.usbShellQuote(old)) \(USBFileView.usbShellQuote(new)) && echo OK || echo '@@ERR@@重命名失败'"
        await runWrite(cmd, successToast: "已重命名为 \(newName)")
    }

    private func makeFolder(named name: String) async {
        guard UsbFormat.validFileName(name) else {
            actionError = "名称不能为空，也不能包含 / 或 \\ 或以 . 开头"
            return
        }
        guard !mount.isEmpty else { actionError = "未检测到 U 盘"; return }
        let target = absDir + "/" + name
        let cmd = "[ -e \(USBFileView.usbShellQuote(target)) ] && { echo '@@ERR@@同名文件夹已存在'; exit 0; }; mkdir -p \(USBFileView.usbShellQuote(target)) && echo OK || echo '@@ERR@@创建失败'"
        await runWrite(cmd, successToast: "已创建文件夹 \(name)")
    }

    private func remove(_ item: USBFileItem) async {
        let target = absDir + "/" + item.name
        // 只允许删 U 盘挂载点内的路径，双保险。
        guard !mount.isEmpty, target.hasPrefix(mount + "/") else {
            actionError = "路径不合法，已取消删除"
            return
        }
        let cmd = "rm -rf \(USBFileView.usbShellQuote(target)) && echo OK || echo '@@ERR@@删除失败'"
        await runWrite(cmd, successToast: "已删除 \(item.name)")
    }

    private func runWrite(_ cmd: String, successToast: String) async {
        actionError = nil
        busy = true
        defer { busy = false }
        do {
            let output = try await model.execute(cmd, timeout: 25)
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("@@ERR@@") {
                actionError = String(trimmed.dropFirst(7))
                return
            }
            showToast(successToast)
            await load()
        } catch is CancellationError {
            return
        } catch {
            actionError = "操作失败：\(error.localizedDescription)"
        }
    }

    private func showToast(_ text: String) {
        toastText = text
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if toastText == text { toastText = nil }
        }
    }

    // MARK: - 解析与转义

    /// 把 shell 的结构化输出解析成条目。分隔符 `@@E@@` 之后是按 tab 切的字段。
    private static func parseListing(_ output: String) ->
        (items: [USBFileItem], mount: String, total: Int64, used: Int64, avail: Int64, error: String?) {
        var items: [USBFileItem] = []
        var mount = ""
        var total: Int64 = 0, used: Int64 = 0, avail: Int64 = 0
        var error: String?
        for line in output.split(separator: "\n") {
            let s = String(line)
            if s.hasPrefix("@@ERR@@") {
                error = String(s.dropFirst(7))
            } else if s.hasPrefix("@@MOUNT@@") {
                mount = String(s.dropFirst(9))
            } else if s.hasPrefix("@@DF@@") {
                let nums = String(s.dropFirst(6)).split(separator: " ").compactMap { Int64($0) }
                if nums.count >= 3 { total = nums[0]; used = nums[1]; avail = nums[2] }
            } else if s.hasPrefix("@@E@@") {
                let fields = String(s.dropFirst(5)).components(separatedBy: "\t")
                guard fields.count >= 5 else { continue }
                let name = fields[1]
                guard !name.isEmpty else { continue }
                items.append(USBFileItem(
                    name: name,
                    isDir: fields[0] == "D",
                    size: Int64(fields[2]) ?? 0,
                    timeText: fields[3],
                    encrypted: fields[4] == "1"
                ))
            }
        }
        return (items, mount, total, used, avail, error)
    }

    /// 与 AppModel.shQuote 等价：把字符串塞进 shell 单引号，内部单引号写成 '\''。
    private static func usbShellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - 格式化 / 校验

private enum UsbFormat {
    static func bytes(_ value: Int64) -> String {
        if value < 1024 { return "\(value) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var v = Double(value) / 1024
        var i = 0
        while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
        return String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, units[i])
    }

    static func isImage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "webp", "bmp", "heic"].contains(ext)
    }

    /// 网格占位色：按文件名散列到固定的几种柔和色，和预览图的多色块一致。
    static func placeholderColor(for name: String) -> Color {
        let palette: [Color] = [
            Color.blue.opacity(0.55), Color.purple.opacity(0.55),
            Color.teal.opacity(0.55), Color.orange.opacity(0.55),
            Color.pink.opacity(0.55), Color.green.opacity(0.55),
            Color.red.opacity(0.55), Color.gray.opacity(0.55)
        ]
        var hash = 0
        for c in name.unicodeScalars { hash = (hash &* 31 + Int(c.value)) & 0x7fffffff }
        return palette[hash % palette.count]
    }

    /// 文件名白名单：非空、不以 . 开头、不含 / 和 \ —— 与 U 盘插件的约定一致。
    static func validFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") &&
        !name.contains("/") && !name.contains("\\")
    }
}

// MARK: - 输入弹窗

private struct UsbTextInputOverlay: View {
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

// MARK: - 骨架屏

private struct UsbSkeleton: View {
    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<5, id: \.self) { _ in
                HStack(spacing: 12) {
                    SkeletonBar(width: 26, height: 26, radius: 7)
                    VStack(alignment: .leading, spacing: 6) {
                        SkeletonBar(width: 150, height: 13)
                        SkeletonBar(width: 90, height: 10)
                    }
                    Spacer()
                }
                .padding(.vertical, 8)
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: UI.cardRadius, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        }
    }
}

// MARK: - QuickLook 预览

private struct UsbQuickLook: View {
    let url: URL
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            UsbQLRepresentable(url: url)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

private struct UsbQLRepresentable: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        return c
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - 系统分享面板

private enum UsbShare {
    @MainActor
    static func present(_ urls: [URL], subject: String) async {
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
