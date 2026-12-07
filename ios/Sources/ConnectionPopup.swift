import SwiftUI

/// 连接弹窗所处阶段。弹窗只负责把状态演出来，连接动作仍由 AppModel 执行。
enum ConnectionPhase: Equatable {
    case connecting
    case connected
    case failed(String)

    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// 打开 App 自动连接时盖在界面上的进度卡：
/// 握手 → 读信息 → 完成，成功后自动收起，失败则给出重试。
struct ConnectionPopupView: View {
    @Environment(\.colorScheme) private var scheme

    let phase: ConnectionPhase
    let routerTitle: String
    let routerSubtitle: String
    let startedAt: Date?
    let onDismiss: () -> Void
    let onRetry: () -> Void
    /// 主动中止这次连接，并退回连接前的状态。
    let onCancel: () -> Void

    @State private var spin = false

    private var tint: Color {
        switch phase {
        case .connecting: return .blue
        case .connected: return .green
        case .failed: return .red
        }
    }

    private var headline: String {
        switch phase {
        case .connecting: return "正在连接路由器"
        case .connected: return "连接成功"
        case .failed: return "连接失败"
        }
    }

    private var primaryHost: String {
        let title = routerTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = routerSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return sub }
        if sub.isEmpty || sub == title { return title }
        if sub.contains(title) { return sub }
        return "\(title) · \(sub)"
    }

    var body: some View {
        ZStack {
            Color.black.opacity(scheme == .dark ? 0.34 : 0.14)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}

            VStack(alignment: .leading, spacing: 14) {
                headerRow

                switch phase {
                case .failed(let message):
                    failedDetail(message)
                case .connecting, .connected:
                    steps
                }

                buttons
            }
            .frame(width: 292)
            .padding(.horizontal, 18)
            .padding(.vertical, 18)
            .background {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(.ultraThinMaterial)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(scheme == .dark ? 0.18 : 0.55), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(scheme == .dark ? 0.40 : 0.16), radius: 28, y: 12)
        }
    }

    // MARK: - 紧凑横排头部

    private var headerRow: some View {
        HStack(spacing: 12) {
            badge

            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.primary)
                if !primaryHost.isEmpty {
                    Text(primaryHost)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if phase.isConnecting, let start = startedAt {
                TimelineView(.periodic(from: start, by: 1)) { context in
                    Text("\(max(0, Int(context.date.timeIntervalSince(start))))s")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
        }
    }

    // MARK: - 左侧圆角徽章

    private var badge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(tint.opacity(0.16))
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.8)

            if phase.isConnecting {
                Circle()
                    .trim(from: 0, to: 0.7)
                    .stroke(tint.opacity(0.85),
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .frame(width: 30, height: 30)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(spin ? .linear(duration: 1).repeatForever(autoreverses: false) : nil,
                               value: spin)
                    .onAppear { restartSpin() }
                    .onChange(of: phase) { _, next in
                        if next.isConnecting {
                            restartSpin()
                        } else {
                            spin = false
                        }
                    }

                RouterGlyph(size: 17, tint: tint)
            } else {
                Image(systemName: iconName)
                    .font(.system(size: phase.isConnected ? 20 : 18,
                                  weight: phase.isConnected ? .bold : .semibold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 44, height: 44)
    }

    private var iconName: String {
        phase.isConnected ? "checkmark" : "exclamationmark.triangle.fill"
    }

    private func restartSpin() {
        spin = false
        DispatchQueue.main.async {
            guard phase.isConnecting else { return }
            spin = true
        }
    }

    // MARK: - 步骤

    private enum StepState: Equatable {
        case done
        case active
        case idle
    }

    private var steps: some View {
        VStack(spacing: 8) {
            stepRow("建立 SSH 会话",
                    state: phase.isConnecting ? .active : .done)
            stepRow("读取路由器信息",
                    state: phase.isConnected ? .done : .idle)
            stepRow("开始实时监控",
                    state: phase.isConnected ? .done : .idle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            Color.primary.opacity(scheme == .dark ? 0.07 : 0.045),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    private func stepRow(_ text: String, state: StepState) -> some View {
        let statusText: String
        let statusColor: Color
        switch state {
        case .done:
            statusText = "已完成"
            statusColor = Color.green
        case .active:
            statusText = "进行中"
            statusColor = Color.blue
        case .idle:
            statusText = "等待"
            statusColor = Color.secondary
        }

        return HStack(spacing: 9) {
            Group {
                switch state {
                case .done:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.green)
                case .active:
                    ProgressView()
                        .scaleEffect(0.6)
                case .idle:
                    Image(systemName: "circle")
                        .foregroundStyle(Color(.tertiaryLabel))
                }
            }
            .font(.caption)
            .frame(width: 16, height: 16)

            Text(text)
                .font(.system(size: 12.5, weight: state == .idle ? .regular : .medium))
                .foregroundStyle(state == .idle ? Color.secondary : Color.primary)

            Spacer(minLength: 4)

            Text(statusText)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(statusColor)
        }
    }

    // MARK: - 失败说明

    private func failedDetail(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("请检查地址、密码，或确认路由器已开启 SSH。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(Color.red)
                .lineLimit(3)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(
                    Color.red.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
        }
    }

    // MARK: - 按钮

    @ViewBuilder
    private var buttons: some View {
        switch phase {
        case .connecting:
            HStack(spacing: 10) {
                SheetOverlayButton(title: "在后台继续") { onDismiss() }
                SheetOverlayButton(title: "停止连接", tint: .red) { onCancel() }
            }
        case .connected:
            EmptyView()
        case .failed:
            HStack(spacing: 10) {
                SheetOverlayButton(title: "关闭") { onDismiss() }
                SheetOverlayButton(title: "重试", tint: .blue) { onRetry() }
            }
        }
    }
}
