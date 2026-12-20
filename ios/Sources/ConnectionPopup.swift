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

/// 打开 App 自动连接时盖在界面上的轻量玻璃状态卡：
/// - 连接中：柔和旋环 + 横向三步节点 + 后台/取消双键；
/// - 连接成功：极简居中 HUD（绿晕对勾 + 标题 + 主机，不再堆叠三行步骤日志）；
/// - 连接失败：柔和红晕图标 + 精炼错误原因 + 关闭/重试双键。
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
        case .connecting: return Color.blue
        case .connected: return Color.green
        case .failed: return Color.red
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

    private var cardWidth: CGFloat {
        switch phase {
        case .connected: return 226
        case .connecting: return 278
        case .failed: return 284
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(scheme == .dark ? 0.24 : 0.08)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}

            Group {
                switch phase {
                case .connected:
                    connectedBody
                case .connecting:
                    connectingBody
                case .failed(let message):
                    failedBody(message)
                }
            }
            .frame(width: cardWidth)
            .padding(.horizontal, phase.isConnected ? 20 : 18)
            .padding(.vertical, phase.isConnected ? 22 : 18)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.28 : 0.12), radius: 26, y: 12)
        }
    }

    // MARK: - 连接成功（极简苹果风 HUD）

    private var connectedBody: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.green.opacity(0.24), Color.green.opacity(0.05)],
                            center: .center,
                            startRadius: 4,
                            endRadius: 30
                        )
                    )
                    .frame(width: 56, height: 56)
                Circle()
                    .strokeBorder(Color.green.opacity(0.32), lineWidth: 1)
                    .frame(width: 56, height: 56)
                Image(systemName: "checkmark")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Color.green)
            }

            VStack(spacing: 4) {
                Text("连接成功")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.primary)
                if !primaryHost.isEmpty {
                    Text(primaryHost)
                        .font(.system(size: 12.5))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    // MARK: - 连接中（旋环 + 横向三步进度 + 双按钮）

    private var connectingBody: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.12))
                    .frame(width: 52, height: 52)
                Circle()
                    .stroke(Color.blue.opacity(0.16), lineWidth: 2.2)
                    .frame(width: 44, height: 44)
                Circle()
                    .trim(from: 0, to: 0.68)
                    .stroke(Color.blue,
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .frame(width: 44, height: 44)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(spin ? .linear(duration: 1.0).repeatForever(autoreverses: false) : nil,
                               value: spin)
                    .onAppear { restartSpin() }
                    .onChange(of: phase) { _, next in
                        if next.isConnecting {
                            restartSpin()
                        } else {
                            spin = false
                        }
                    }
                RouterGlyph(size: 19, tint: Color.blue)
            }

            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Text("正在连接路由器")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.primary)
                    if let start = startedAt {
                        TimelineView(.periodic(from: start, by: 1)) { context in
                            Text("\(max(0, Int(context.date.timeIntervalSince(start))))s")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                    }
                }
                if !primaryHost.isEmpty {
                    Text(primaryHost)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            connectingStepStrip

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    glassPopupButton("后台继续", tint: nil) { onDismiss() }
                    glassPopupButton("停止连接", tint: .red) { onCancel() }
                }
            }
        }
    }

    private var connectingStepStrip: some View {
        HStack(spacing: 6) {
            stepNode("SSH 握手", active: true)
            Capsule()
                .fill(Color.primary.opacity(0.14))
                .frame(height: 1.5)
            stepNode("读取信息", active: false)
            Capsule()
                .fill(Color.primary.opacity(0.14))
                .frame(height: 1.5)
            stepNode("实时监控", active: false)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private func stepNode(_ title: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(active ? Color.blue : Color.primary.opacity(0.22))
                .frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: 11, weight: active ? .medium : .regular))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .fixedSize()
        }
    }

    // MARK: - 连接失败

    private func failedBody(_ message: String) -> some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.14))
                    .frame(width: 50, height: 50)
                Circle()
                    .strokeBorder(Color.red.opacity(0.26), lineWidth: 0.9)
                    .frame(width: 50, height: 50)
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.red)
            }

            VStack(spacing: 4) {
                Text("连接失败")
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                if !primaryHost.isEmpty {
                    Text(primaryHost)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.red)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("请检查地址、密码，或确认路由器已开启 SSH。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                Color.red.opacity(scheme == .dark ? 0.14 : 0.08),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    glassPopupButton("关闭", tint: nil) { onDismiss() }
                    glassPopupButton("重试", tint: .blue) { onRetry() }
                }
            }
        }
    }

    private func glassPopupButton(_ title: String, tint: Color?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint ?? Color.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(
            tint.map { .regular.tint($0.opacity(0.18)).interactive() } ?? .regular.interactive(),
            in: Capsule()
        )
    }

    private func restartSpin() {
        spin = false
        DispatchQueue.main.async {
            guard phase.isConnecting else { return }
            spin = true
        }
    }
}
