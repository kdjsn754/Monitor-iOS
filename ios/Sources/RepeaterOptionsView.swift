import SwiftUI

/// 中继设置（v3.8.0 重做）。
///
/// 两条底层通道严格对齐固件 `gl-repeater` 与 `oui-httpd/rpc/repeater`：
/// 1. 全局策略（启用、自动切换已保存网络、频段选择、智能重连）→ 写 UCI + `ubus call repeater reload`；
/// 2. 当前网络选项（启用伪装、公共热点认证模式、MAC 模式：出厂 / 随机 / 手动）→ 走 `ubus call repeater connect`（MAC 使用 JSON 对象负载）；
/// 保存完调用 `forceFreshNetworkRefresh()` 清掉慢档缓存并刷新，确保开关和状态如实落盘生效。
struct RepeaterOptionsView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    private var rep: RepeaterInfo { model.network.repeater }

    @State private var seeded = false
    @State private var enabled = true
    @State private var autoSwitch = true
    @State private var lockBand = ""
    @State private var smartReconnect = false
    @State private var disguise = false
    @State private var autoPortal = false
    @State private var macMode = "default"
    @State private var macAddress = ""

    @State private var busy = false
    @State private var errorText: String?

    private var macChoices: [RepeaterChoice] {
        var list = rep.macModeChoices
        if rep.macMode == "clone" || macMode == "clone" {
            list.append(RepeaterChoice(label: "克隆", value: "clone"))
        }
        return list
    }

    private var macChanged: Bool {
        if macMode != rep.macMode { return true }
        if macMode == "random" || macMode == "manual" || macMode == "clone" {
            let lhs = RepeaterInfo.normalizedMAC(macAddress) ?? macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            let rhs = RepeaterInfo.normalizedMAC(rep.macAddress) ?? rep.macAddress
            return lhs != rhs
        }
        return false
    }

    private var dirty: Bool {
        guard seeded else { return false }
        return enabled != rep.enabled
            || autoSwitch != rep.autoSwitch
            || lockBand != rep.lockBand
            || smartReconnect != rep.smartReconnect
            || disguise != rep.disguise
            || autoPortal != rep.autoPortal
            || macChanged
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                policyCard
                identityAndMacCard

                if let errorText { errorCard(errorText) }
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("中继设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if busy {
                    ProgressView().controlSize(.small)
                } else if dirty {
                    Button("保存") { Task { await save() } }
                        .fontWeight(.semibold)
                        .navBarTint()
                }
            }
        }
        .onAppear(perform: seed)
    }

    // MARK: - 连接策略

    private var policyCard: some View {
        CardPanel("连接策略", icon: "antenna.radiowaves.left.and.right") {
            toggleRow("启用中继", isOn: $enabled)
            CardRule()
            toggleRow("自动切换已保存网络", isOn: $autoSwitch)
            CardRule()
            menuRow("频段选择", selection: $lockBand) {
                ForEach(rep.bandChoices) { item in
                    Text(item.label).tag(item.value)
                }
            }
            CardRule()
            toggleRow("智能重连", isOn: $smartReconnect)
        }
    }

    // MARK: - 身份与 MAC 设置

    private var identityAndMacCard: some View {
        let hasNetwork = !rep.ssid.isEmpty
        return CardPanel("当前网络选项", icon: "theatermasks",
                         trailing: hasNetwork ? rep.ssid : "未连接网络") {
            Group {
                toggleRow("启用伪装", isOn: $disguise)
                CardRule()
                toggleRow("公共热点认证模式", isOn: $autoPortal)
                CardRule()
                macSection
            }
            .disabled(!hasNetwork || busy)
            .opacity(hasNetwork ? 1 : 0.55)

            if !hasNetwork {
                Text("当前没有已保存的上级 Wi-Fi，请先返回上一页连接一个网络。")
                    .font(UI.label())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
        }
    }

    private var macSection: some View {
        let dark = colorScheme == .dark
        return VStack(alignment: .leading, spacing: 10) {
            menuRow("MAC 地址模式", selection: $macMode) {
                ForEach(macChoices) { item in
                    Text(item.label).tag(item.value)
                }
            }
            .onChange(of: macMode) { _, next in
                if next == "random" && RepeaterInfo.normalizedMAC(macAddress) == nil {
                    macAddress = RepeaterInfo.randomLocalMAC()
                }
            }

            if macMode == "random" {
                HStack(spacing: 8) {
                    Text(macAddress.isEmpty ? "保存时自动生成" : macAddress)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Button {
                        macAddress = RepeaterInfo.randomLocalMAC()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11, weight: .semibold))
                            Text("换一个")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.blue.opacity(dark ? 0.16 : 0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, 6)
            } else if macMode == "manual" {
                HStack(spacing: 8) {
                    Text("自定义 MAC")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    TextField("02:11:22:33:44:55", text: $macAddress)
                        .font(.system(size: 13.5, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            Color.primary.opacity(dark ? 0.10 : 0.05),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                }
                .padding(.bottom, 6)
            } else if macMode == "clone" {
                Text("当前使用克隆地址：\(macAddress.isEmpty ? "—" : macAddress)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            } else {
                Text("使用路由器出厂硬件 MAC 地址。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
        }
    }

    // MARK: - 行与提示

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .font(UI.row())
            .blueSwitch()
            .padding(.vertical, UI.rowPadding)
            .disabled(busy)
    }

    private func menuRow<Value: Hashable, Content: View>(_ title: String,
                                                         selection: Binding<Value>,
                                                         @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title).font(UI.row())
            Spacer(minLength: 8)
            Picker(title, selection: selection) { content() }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(.primary)
                .disabled(busy)
        }
        .padding(.vertical, UI.rowPadding)
    }

    private func errorCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { errorText = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22).opacity(0.7))
                    .padding(2)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.85, green: 0.25, blue: 0.22).opacity(0.08))
        }
    }

    // MARK: - 读写

    private func seed() {
        guard !seeded else { return }
        refill()
        seeded = true
    }

    private func refill() {
        enabled = rep.enabled
        autoSwitch = rep.autoSwitch
        lockBand = rep.lockBand
        smartReconnect = rep.smartReconnect
        disguise = rep.disguise
        autoPortal = rep.autoPortal
        macMode = rep.macMode
        macAddress = rep.macAddress
    }

    private func save() async {
        guard !busy else { return }
        errorText = nil

        let wasEnabled = rep.enabled
        let optionsChanged = enabled != rep.enabled
            || autoSwitch != rep.autoSwitch
            || lockBand != rep.lockBand
            || smartReconnect != rep.smartReconnect
        let netChanged = disguise != rep.disguise
            || autoPortal != rep.autoPortal
            || macChanged

        let hasNetwork = !rep.ssid.isEmpty
        var validatedMac: String? = nil
        if (netChanged || (enabled && !wasEnabled)), enabled, hasNetwork {
            switch macMode {
            case "random":
                validatedMac = RepeaterInfo.normalizedMAC(macAddress) ?? RepeaterInfo.randomLocalMAC()
            case "manual", "clone":
                guard let norm = RepeaterInfo.normalizedMAC(macAddress) else {
                    errorText = "手动 MAC 地址格式不正确，请填写如 02:11:22:33:44:55 的 6 组十六进制数。"
                    return
                }
                validatedMac = norm
            default:
                validatedMac = ""
            }
        }

        busy = true
        if optionsChanged {
            if let problem = await model.applyRepeaterOptions(autoSwitch: autoSwitch,
                                                              lockBand: lockBand,
                                                              smartReconnect: smartReconnect,
                                                              enabled: enabled) {
                busy = false
                errorText = problem
                return
            }
        }

        let needConnect = (netChanged || (enabled && !wasEnabled)) && enabled && hasNetwork
        if needConnect {
            if let problem = await model.applyRepeaterNetwork(ssid: rep.ssid,
                                                              key: rep.key,
                                                              bssid: rep.bssid,
                                                              disguise: disguise,
                                                              autoPortal: autoPortal,
                                                              macMode: macMode,
                                                              macAddress: validatedMac) {
                busy = false
                errorText = problem
                return
            }
        }

        busy = false
        model.notice = Notice(kind: .ok, title: "中继设置已保存", detail: rep.ssid)
        await model.forceFreshNetworkRefresh()
        refill()
    }
}
