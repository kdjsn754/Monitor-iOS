import SwiftUI
import UIKit

// MARK: - 代理实时日志模型

enum ProxyLogLevel: Hashable {
    case info
    case tip
    case warn
    case error
    case plain

    var badge: String? {
        switch self {
        case .info:  return "[信息]"
        case .tip:   return "[提示]"
        case .warn:  return "[警告]"
        case .error: return "[错误]"
        case .plain: return nil
        }
    }
}

struct ProxyLogLine: Identifiable, Hashable {
    let id = UUID()
    let time: String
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
        return ProxyLogLine(time: t, level: level, message: message, raw: "\(t) \(message)")
    }

    /// 解析路由器 `/tmp/openclash.log` 原文行（兼容中英文标签与无时间戳行）。
    static func parse(_ rawLine: String) -> ProxyLogLine? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var rest = trimmed
        var time = ""

        // 匹配 YYYY-MM-DD HH:MM:SS（19 字符）
        if rest.count >= 19 {
            let prefix19 = String(rest.prefix(19))
            let chars = Array(prefix19)
            if chars[4] == "-", chars[7] == "-", chars[10] == " ", chars[13] == ":", chars[16] == ":" {
                time = prefix19
                rest = String(rest.dropFirst(19)).trimmingCharacters(in: .whitespaces)
            }
        }
        if time.isEmpty {
            time = nowString()
        }

        var level: ProxyLogLevel = .info
        let tagRules: [(String, ProxyLogLevel)] = [
            ("[信息]", .info),
            ("[提示]", .tip),
            ("[警告]", .warn),
            ("[错误]", .error),
            ("Info:", .info),
            ("Tip:", .tip),
            ("Warning:", .warn),
            ("Warn:", .warn),
            ("Error:", .error),
            ("ERR:", .error)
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
            } else if rest.contains("User-Agent") || rest.contains("提示") || rest.contains("注意") {
                level = .tip
            } else {
                level = .info
            }
        }

        return ProxyLogLine(time: time, level: level, message: rest, raw: trimmed)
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
        // 去重：防止同一时间戳+正文在收尾捞取时重复追加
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

// MARK: - 实时日志进度弹窗

struct ProxyLogOverlayView: View {
    let session: ProxyLogSession
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false
    @State private var pulse = false

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            Color.black.opacity(isDark ? 0.56 : 0.34)
                .ignoresSafeArea()
                .onTapGesture {
                    if !session.phase.isRunning { onClose() }
                }

            VStack(spacing: 0) {
                headerBar
                CardRule()
                logStreamArea
                footerBar
            }
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(isDark ? Color.black.opacity(0.28) : Color.white.opacity(0.68))
                    }
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isDark ? 0.28 : 0.85),
                                Color.white.opacity(isDark ? 0.08 : 0.30)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            }
            .shadow(color: .black.opacity(isDark ? 0.45 : 0.18), radius: 26, y: 12)
            .padding(.horizontal, 16)
            .frame(maxWidth: 420)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    // MARK: - 顶部标题与 LIVE 指示

    private var headerBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("日志")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(session.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if !session.subtitle.isEmpty {
                    Text(session.subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            statusBadge
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch session.phase {
        case .running:
            HStack(spacing: 5) {
                Circle()
                    .fill(Color(red: 0.13, green: 0.72, blue: 0.46))
                    .frame(width: 7, height: 7)
                    .opacity(pulse ? 1.0 : 0.32)
                Text("LIVE")
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.08, green: 0.58, blue: 0.38))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color(red: 0.13, green: 0.72, blue: 0.46).opacity(isDark ? 0.18 : 0.12))
            )

        case .succeeded:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                Text("完成")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(Color(red: 0.08, green: 0.58, blue: 0.38))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color(red: 0.13, green: 0.72, blue: 0.46).opacity(isDark ? 0.20 : 0.14))
            )

        case .failed:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("失败")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(.red)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.red.opacity(isDark ? 0.22 : 0.12))
            )
        }
    }

    // MARK: - 滚动日志正文区

    private var logStreamArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if session.lines.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("正在等待路由器返回实时日志…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
                } else {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(session.lines) { line in
                            ProxyLogRowView(line: line, isDark: isDark)
                                .id(line.id)
                        }
                        Color.clear.frame(height: 2).id("PROXY_LOG_BOTTOM")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                }
            }
            .scrollIndicators(.visible)
            .frame(height: 290)
            .background(
                isDark
                    ? Color.black.opacity(0.28)
                    : Color(.systemBackground).opacity(0.86)
            )
            .onChange(of: session.lines.count) { _, _ in
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo("PROXY_LOG_BOTTOM", anchor: .bottom)
                }
            }
        }
    }

    // MARK: - 底部状态汇总 + 已用时 + 操作钮

    private var footerBar: some View {
        VStack(spacing: 0) {
            if case .succeeded(let summary) = session.phase, !summary.isEmpty {
                resultBanner(text: summary, isError: false)
            } else if case .failed(let reason) = session.phase, !reason.isEmpty {
                resultBanner(text: reason, isError: true)
            }

            CardRule()

            HStack(spacing: 10) {
                TimelineView(.periodic(from: session.startedAt, by: 1)) { ctx in
                    let end = session.finishedAt ?? ctx.date
                    let secs = max(0, Int(end.timeIntervalSince(session.startedAt)))
                    HStack(spacing: 4) {
                        Text("已用时")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                        Text(String(format: "%02d:%02d", secs / 60, secs % 60))
                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                    }
                }

                Spacer(minLength: 8)

                if !session.lines.isEmpty {
                    Button {
                        UIPasteboard.general.string = session.fullLogText
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(copied ? "已复制" : "复制")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(isDark ? 0.12 : 0.07))
                        )
                    }
                    .buttonStyle(.plain)
                }

                if session.phase.isRunning {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("执行中")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(isDark ? 0.10 : 0.06))
                    )
                } else {
                    Button {
                        onClose()
                    } label: {
                        Text("完成")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.blue))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
    }

    private func resultBanner(text: String, isError: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isError ? .red : Color(red: 0.08, green: 0.58, blue: 0.38))
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isError ? .red : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            (isError ? Color.red : Color(red: 0.13, green: 0.72, blue: 0.46))
                .opacity(isDark ? 0.14 : 0.09)
        )
    }
}

// MARK: - 单行日志着色（复刻 OpenClash 实时日志风格）

private struct ProxyLogRowView: View {
    let line: ProxyLogLine
    let isDark: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            // 淡紫时间胶囊
            Text(line.time)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(isDark
                                 ? Color(red: 0.84, green: 0.67, blue: 1.0)
                                 : Color(red: 0.58, green: 0.22, blue: 0.85))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isDark
                              ? Color.purple.opacity(0.24)
                              : Color(red: 0.94, green: 0.87, blue: 0.99))
                )
                .fixedSize()

            // 级别标签胶囊
            if let badge = line.level.badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(levelForeground)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(levelBackground)
                    )
                    .fixedSize()
            }

            // 高亮正文（【...】青绿加粗 + 关键英文加粗）
            Text(styledMessage)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 1.5)
        }
    }

    private var levelForeground: Color {
        switch line.level {
        case .info:
            return isDark ? Color(red: 0.36, green: 0.86, blue: 0.78) : Color(red: 0.04, green: 0.56, blue: 0.52)
        case .tip:
            return isDark ? Color(red: 1.0, green: 0.72, blue: 0.38) : Color(red: 0.84, green: 0.42, blue: 0.06)
        case .warn:
            return isDark ? Color(red: 1.0, green: 0.80, blue: 0.30) : Color(red: 0.72, green: 0.48, blue: 0.0)
        case .error:
            return isDark ? Color(red: 1.0, green: 0.48, blue: 0.48) : Color(red: 0.82, green: 0.15, blue: 0.18)
        case .plain:
            return .secondary
        }
    }

    private var levelBackground: Color {
        switch line.level {
        case .info:
            return isDark ? Color.teal.opacity(0.24) : Color(red: 0.85, green: 0.96, blue: 0.95)
        case .tip:
            return isDark ? Color.orange.opacity(0.24) : Color(red: 0.99, green: 0.91, blue: 0.83)
        case .warn:
            return isDark ? Color.yellow.opacity(0.22) : Color(red: 0.99, green: 0.95, blue: 0.80)
        case .error:
            return isDark ? Color.red.opacity(0.25) : Color(red: 0.99, green: 0.88, blue: 0.88)
        case .plain:
            return Color.primary.opacity(0.08)
        }
    }

    private var styledMessage: AttributedString {
        var result = AttributedString()
        let text = line.message
        let accent = isDark
            ? Color(red: 0.36, green: 0.86, blue: 0.74)
            : Color(red: 0.04, green: 0.54, blue: 0.42)

        var idx = text.startIndex
        while idx < text.endIndex {
            if let open = text[idx...].firstIndex(of: "【"),
               let close = text[open...].firstIndex(of: "】") {
                if open > idx {
                    result.append(highlightKeywords(String(text[idx..<open])))
                }
                let endBracket = text.index(after: close)
                var segment = AttributedString(String(text[open..<endBracket]))
                segment.foregroundColor = accent
                segment.font = .system(size: 12, weight: .semibold)
                result.append(segment)
                idx = endBracket
            } else {
                result.append(highlightKeywords(String(text[idx...])))
                break
            }
        }
        return result
    }

    private func highlightKeywords(_ plain: String) -> AttributedString {
        var attr = AttributedString(plain)
        let boldTerms = ["test is successful", "User-Agent", "successful", "failed"]
        for term in boldTerms {
            var searchStart = attr.startIndex
            while let range = attr[searchStart...].range(of: term) {
                attr[range].font = .system(size: 12, weight: .bold)
                if term == "failed" {
                    attr[range].foregroundColor = .red
                }
                searchStart = range.upperBound
            }
        }
        return attr
    }
}
