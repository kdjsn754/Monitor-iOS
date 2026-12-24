import SwiftUI
import UIKit

// MARK: - OpenClash 官方 .lmo 中文翻译引擎（bit-for-bit 对齐 OpenClash common.js）

@MainActor
final class OpenClashI18nCatalog {
    static let shared = OpenClashI18nCatalog()

    private var loadedHost: String?
    private var table: [UInt32: String] = [:]

    private init() {}

    var isLoaded: Bool { !table.isEmpty }

    func needsLoad(for host: String) -> Bool {
        loadedHost != host || table.isEmpty
    }

    func load(lmoData: Data, for host: String) {
        let parsed = Self.parseLMO(lmoData)
        if !parsed.isEmpty {
            table = parsed
            loadedHost = host
        }
    }

    func translate(_ text: String) -> String {
        guard !text.isEmpty, !table.isEmpty else { return text }
        let canon = Self.canonicalBytes(Array(text.utf8))
        let hash = Self.sfhHash(canon)
        return table[hash] ?? text
    }

    func translateLogLine(_ line: String) -> String {
        guard !line.isEmpty, !table.isEmpty else { return line }
        var out = ""
        var rest = line

        if rest.count >= 20 {
            let prefix19 = String(rest.prefix(19))
            let chars = Array(prefix19)
            if chars[4] == "-", chars[7] == "-", chars[10] == " ", chars[13] == ":", chars[16] == ":" {
                out = String(rest.prefix(20))
                rest = String(rest.dropFirst(20))
                if rest.hasPrefix("["), let closeBracket = rest.firstIndex(of: "]") {
                    let afterBracket = rest.index(after: closeBracket)
                    if afterBracket < rest.endIndex, rest[afterBracket] == " " {
                        let inner = String(rest[rest.index(after: rest.startIndex)..<closeBracket])
                        out += "[\(translate(inner))] "
                        rest = String(rest[rest.index(after: afterBracket)...])
                    }
                }
            }
        }

        var idx = rest.startIndex
        while idx < rest.endIndex {
            if let open = rest[idx...].firstIndex(of: "【") {
                if open > idx {
                    out += translate(String(rest[idx..<open]))
                }
                if let close = rest[rest.index(after: open)...].firstIndex(of: "】") {
                    let nextIdx = rest.index(after: close)
                    out += String(rest[open..<nextIdx])
                    idx = nextIdx
                } else {
                    out += String(rest[open...])
                    break
                }
            } else {
                out += translate(String(rest[idx...]))
                break
            }
        }
        return out
    }

    nonisolated private static func canonicalBytes(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var prevSpace = true
        for b in bytes {
            if b == 32 || (b >= 9 && b <= 13) {
                if !prevSpace { out.append(32) }
                prevSpace = true
            } else {
                out.append(b)
                prevSpace = false
            }
        }
        if out.last == 32 { out.removeLast() }
        return out
    }

    nonisolated private static func sfhHash(_ bytes: [UInt8]) -> UInt32 {
        let len = bytes.count
        if len <= 0 { return 0 }
        var hash = UInt32(truncatingIfNeeded: len)
        let rem = len & 3
        let words = len >> 2
        var off = 0

        @inline(__always)
        func get16(_ at: Int) -> UInt32 {
            UInt32(bytes[at]) | (UInt32(bytes[at + 1]) << 8)
        }

        for _ in 0..<words {
            hash = hash &+ get16(off)
            let tmp = (get16(off + 2) << 11) ^ hash
            hash = (hash << 16) ^ tmp
            off += 4
            hash = hash &+ (hash >> 11)
        }

        switch rem {
        case 3:
            hash = hash &+ get16(off)
            hash ^= (hash << 16)
            hash ^= (UInt32(bytes[off + 2]) << 18)
            hash = hash &+ (hash >> 11)
        case 2:
            hash = hash &+ get16(off)
            hash ^= (hash << 11)
            hash = hash &+ (hash >> 17)
        case 1:
            hash = hash &+ UInt32(bytes[off])
            hash ^= (hash << 10)
            hash = hash &+ (hash >> 1)
        default:
            break
        }

        hash ^= (hash << 3)
        hash = hash &+ (hash >> 5)
        hash ^= (hash << 4)
        hash = hash &+ (hash >> 17)
        hash ^= (hash << 25)
        hash = hash &+ (hash >> 6)
        return hash
    }

    nonisolated private static func parseLMO(_ data: Data) -> [UInt32: String] {
        let size = data.count
        guard size >= 24 else { return [:] }
        let bytes = [UInt8](data)

        @inline(__always)
        func readU32BE(_ at: Int) -> UInt32 {
            (UInt32(bytes[at]) << 24)
                | (UInt32(bytes[at + 1]) << 16)
                | (UInt32(bytes[at + 2]) << 8)
                | UInt32(bytes[at + 3])
        }

        let indexOffset = Int(readU32BE(size - 4))
        guard indexOffset >= 0, indexOffset < size - 4 else { return [:] }
        let count = (size - indexOffset - 4) / 16
        var map: [UInt32: String] = [:]
        map.reserveCapacity(count)

        for i in 0..<count {
            let at = indexOffset + i * 16
            let keyHash = readU32BE(at)
            let offset = Int(readU32BE(at + 8))
            let length = Int(readU32BE(at + 12))
            guard offset >= 0, length >= 0, offset + length <= size else { continue }
            map[keyHash] = String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
        }
        return map
    }
}

// MARK: - 代理实时日志模型

enum ProxyLogLevel: Hashable {
    case info
    case tip
    case warn
    case error
    case plain

    var dotColor: Color {
        switch self {
        case .info:  return .blue
        case .tip:   return .orange
        case .warn:  return .orange
        case .error: return .red
        case .plain: return .secondary
        }
    }
}

struct ProxyLogLine: Identifiable, Hashable {
    let id = UUID()
    let time: String
    let shortTime: String
    let level: ProxyLogLevel
    let message: String
    let raw: String

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func nowString() -> String {
        timeFormatter.string(from: Date())
    }

    static func synthetic(_ message: String, level: ProxyLogLevel = .info) -> ProxyLogLine {
        let t = nowString()
        let short = String(t.suffix(8))
        return ProxyLogLine(time: t, shortTime: short, level: level, message: message, raw: "\(t) \(message)")
    }

    @MainActor
    static func parse(_ rawLine: String) -> ProxyLogLine? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "##OC-REPLAY-RESET##" else { return nil }
        // 过滤 Mihomo/Clash 内核 logrus 行（time="..." / level=...）及后台 Watchdog 杂讯，只留插件日志
        if trimmed.hasPrefix("time=") || trimmed.hasPrefix("level=") || trimmed.contains("[Watchdog]") {
            return nil
        }

        let translated = OpenClashI18nCatalog.shared.translateLogLine(trimmed)
        var rest = translated
        var time = ""

        if rest.count >= 19 {
            let prefix19 = String(rest.prefix(19))
            let chars = Array(prefix19)
            if chars[4] == "-", chars[7] == "-", chars[10] == " ", chars[13] == ":", chars[16] == ":" {
                time = prefix19
                rest = String(rest.dropFirst(19)).trimmingCharacters(in: .whitespaces)
            }
        }
        if time.isEmpty { time = nowString() }
        let shortTime = time.count >= 8 ? String(time.suffix(8)) : time

        var level: ProxyLogLevel = .info
        let tagRules: [(String, ProxyLogLevel)] = [
            ("[信息]", .info), ("[提示]", .tip), ("[警告]", .warn), ("[错误]", .error),
            ("[Info]", .info), ("[Tip]", .tip), ("[Warning]", .warn), ("[Warn]", .warn),
            ("[Error]", .error), ("[Watchdog]", .info),
            ("Info:", .info), ("Tip:", .tip), ("Warning:", .warn), ("Warn:", .warn), ("Error:", .error)
        ]
        var matched = false
        for (prefix, lv) in tagRules {
            if rest.hasPrefix(prefix) {
                level = lv
                rest = String(rest.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                matched = true
                break
            }
        }
        if !matched {
            let lower = rest.lowercased()
            if lower.contains("error") || lower.contains("failed") || rest.contains("失败") || rest.contains("错误") {
                level = .error
            } else if lower.contains("warn") || rest.contains("警告") {
                level = .warn
            } else if rest.contains("User-Agent") || rest.contains("提示") {
                level = .tip
            }
        }

        return ProxyLogLine(time: time, shortTime: shortTime, level: level, message: rest, raw: translated)
    }
}

@MainActor
@Observable
final class ProxyLogSession {
    enum Phase: Equatable {
        case running
        case succeeded(String)
        case failed(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    var title: String
    var subtitle: String
    let startedAt: Date
    var finishedAt: Date?
    var phase: Phase = .running
    var lines: [ProxyLogLine] = []

    init(title: String, subtitle: String = "") {
        self.title = title
        self.subtitle = subtitle
        self.startedAt = Date()
    }

    func appendRaw(_ raw: String) {
        guard let line = ProxyLogLine.parse(raw) else { return }
        if let last = lines.last, last.time == line.time, last.message == line.message {
            return
        }
        lines.append(line)
        if lines.count > 300 {
            lines.removeFirst(lines.count - 300)
        }
    }

    func appendLocal(_ message: String, level: ProxyLogLevel = .info) {
        lines.append(ProxyLogLine.synthetic(message, level: level))
    }

    func finishSuccess(_ summary: String) {
        finishedAt = Date()
        phase = .succeeded(summary)
    }

    func finishFailure(_ reason: String) {
        finishedAt = Date()
        phase = .failed(reason)
    }

    var fullLogText: String {
        lines.map(\.raw).joined(separator: "\n")
    }
}

// MARK: - 极简液态玻璃实时日志弹窗（对齐 ConnectionPopupView 原生苹果风）

struct ProxyLogOverlayView: View {
    let session: ProxyLogSession
    let onClose: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var copied = false
    @State private var spin = false

    var body: some View {
        ZStack {
            Color.black.opacity(scheme == .dark ? 0.24 : 0.08)
                .ignoresSafeArea()
                .onTapGesture {
                    if !session.phase.isRunning { onClose() }
                }

            VStack(spacing: 0) {
                headerSection
                CardRule()
                logScrollSection
                CardRule()
                footerSection
            }
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.28 : 0.12), radius: 26, y: 12)
            .padding(.horizontal, 20)
            .frame(maxWidth: 376)
        }
    }

    // MARK: - 头部（同款柔和光晕状态图标 + 标题 + 实时计时）

    private var headerSection: some View {
        HStack(spacing: 12) {
            statusOrb

            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                TimelineView(.periodic(from: session.startedAt, by: 1)) { ctx in
                    let end = session.finishedAt ?? ctx.date
                    let secs = max(0, Int(end.timeIntervalSince(session.startedAt)))
                    let elapsed = String(format: "%02d:%02d", secs / 60, secs % 60)
                    Text(headerSubtitle(elapsed: elapsed))
                        .font(.system(size: 12))
                        .foregroundStyle(isFailed ? AnyShapeStyle(Color.red) : AnyShapeStyle(Color.secondary))
                        .lineLimit(2)
                        .monospacedDigit()
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
    }

    private var isFailed: Bool {
        if case .failed = session.phase { return true }
        return false
    }

    private var headerTitle: String {
        switch session.phase {
        case .running:   return session.title
        case .succeeded: return "\(session.title)已完成"
        case .failed:    return "\(session.title)失败"
        }
    }

    private func headerSubtitle(elapsed: String) -> String {
        switch session.phase {
        case .running:
            return session.subtitle.isEmpty ? "正在执行 · \(elapsed)" : "\(session.subtitle) · \(elapsed)"
        case .succeeded(let summary):
            return summary.isEmpty ? "耗时 \(elapsed)" : "\(summary) · \(elapsed)"
        case .failed(let reason):
            return reason.isEmpty ? "请检查下方日志 · \(elapsed)" : reason
        }
    }

    @ViewBuilder
    private var statusOrb: some View {
        switch session.phase {
        case .running:
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.12))
                    .frame(width: 38, height: 38)
                Circle()
                    .stroke(Color.blue.opacity(0.18), lineWidth: 2)
                    .frame(width: 30, height: 30)
                Circle()
                    .trim(from: 0, to: 0.68)
                    .stroke(Color.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 30, height: 30)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(spin ? .linear(duration: 1.0).repeatForever(autoreverses: false) : nil, value: spin)
                    .onAppear {
                        spin = false
                        DispatchQueue.main.async { spin = true }
                    }
            }

        case .succeeded:
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.15))
                    .frame(width: 38, height: 38)
                Image(systemName: "checkmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.green)
            }

        case .failed:
            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.15))
                    .frame(width: 38, height: 38)
                Image(systemName: "exclamationmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - 通透极简日志流（无黑框、无荧光紫）

    private var logScrollSection: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if session.lines.isEmpty {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("等待路由器输出日志…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 54)
                } else {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(session.lines) { line in
                            ProxyLogRowView(line: line)
                                .id(line.id)
                        }
                        Color.clear.frame(height: 4).id("PROXY_LOG_BOTTOM")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .frame(height: 270)
            .onAppear {
                scrollToLatest(proxy, animated: false)
            }
            .onChange(of: session.lines.last?.id) { _, _ in
                scrollToLatest(proxy, animated: true)
            }
            .onChange(of: session.phase) { _, _ in
                scrollToLatest(proxy, animated: true)
            }
        }
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo("PROXY_LOG_BOTTOM", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("PROXY_LOG_BOTTOM", anchor: .bottom)
        }
        // 多行折行排版完成后再补滚一拍，避免最新一行停在可视区外。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            proxy.scrollTo("PROXY_LOG_BOTTOM", anchor: .bottom)
        }
    }

    // MARK: - 底部双胶囊按钮（与全 App 按钮语言一致）

    private var footerSection: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.string = session.fullLogText
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .semibold))
                        Text(copied ? "已复制" : "复制日志")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Capsule())
                .disabled(session.lines.isEmpty)
                .opacity(session.lines.isEmpty ? 0.45 : 1)

                Button {
                    if !session.phase.isRunning { onClose() }
                } label: {
                    Text(session.phase.isRunning ? "执行中…" : "完成")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(session.phase.isRunning ? Color.secondary : Color.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(
                    session.phase.isRunning
                        ? .regular
                        : .regular.tint(Color.blue.opacity(0.18)).interactive(),
                    in: Capsule()
                )
                .disabled(session.phase.isRunning)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

// MARK: - 极简单行日志（语义圆点 + 清晰正文 + 轻盈时间）

private struct ProxyLogRowView: View {
    let line: ProxyLogLine

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(line.level.dotColor)
                .frame(width: 6, height: 6)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 2) {
                Text(styledMessage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(line.level == .error ? .red : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(line.shortTime)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
    }

    private var styledMessage: AttributedString {
        var result = AttributedString()
        let text = line.message
        var idx = text.startIndex

        while idx < text.endIndex {
            if let open = text[idx...].firstIndex(of: "【"),
               let close = text[open...].firstIndex(of: "】") {
                if open > idx {
                    result.append(AttributedString(String(text[idx..<open])))
                }
                let endBracket = text.index(after: close)
                var segment = AttributedString(String(text[open..<endBracket]))
                segment.foregroundColor = .blue
                segment.font = .system(size: 12.5, weight: .semibold)
                result.append(segment)
                idx = endBracket
            } else {
                result.append(AttributedString(String(text[idx...])))
                break
            }
        }
        return result
    }
}
