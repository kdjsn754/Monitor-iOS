import SwiftUI

/// 以太网设置（v3.8.0 升级）。
///
/// 保存会自动清掉历史遗留的 `network.wan.disabled='1'`，并在插有网线时直接拉起 `wan` 接口，
/// 保存后调用 `forceFreshNetworkRefresh()` 保证界面立即读回最新 IP 与地址获取方式。
struct EthernetSettingsView: View {
    @Environment(AppModel.self) private var model: AppModel

    private var info: NetworkInfo { model.network }

    @State private var seeded = false
    /// `dhcp` / `static`
    @State private var proto = "dhcp"
    @State private var ip = ""
    @State private var mask = ""
    @State private var gateway = ""
    @State private var dns1 = ""
    @State private var dns2 = ""

    @State private var busy = false
    @State private var errorText: String?

    private var isStatic: Bool { proto == "static" }

    private var dirty: Bool {
        guard seeded else { return false }
        if info.wanDisabled { return true }
        if proto != info.wanProto { return true }
        guard isStatic else { return false }
        let servers = info.wanDNSServers
        return ip != info.wanIP || mask != info.wanMask || gateway != info.wanGateway
            || dns1 != (servers.first ?? "") || dns2 != (servers.count > 1 ? servers[1] : "")
    }

    private var formComplete: Bool {
        !isStatic || (!ip.isEmpty && !mask.isEmpty && !gateway.isEmpty)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                if info.wanDisabled {
                    WifiTipBanner(
                        text: "以太网口当前处于停用状态，保存设置后将自动重新启用并应用新配置。",
                        tint: .orange
                    )
                }
                protoCard
                if isStatic { addressCard }
                portCard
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
        .navigationTitle("以太网设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if busy {
                    ProgressView().controlSize(.small)
                } else if dirty, formComplete {
                    Button("保存") { Task { await save() } }
                        .fontWeight(.semibold)
                        .navBarTint()
                }
            }
        }
        .onAppear(perform: seed)
    }

    // MARK: - 怎么拿地址

    private var protoCard: some View {
        CardPanel("地址获取方式", icon: "network") {
            HStack(spacing: 8) {
                Text("方式").font(UI.row())
                Spacer(minLength: 8)
                Picker("方式", selection: $proto) {
                    Text("自动（DHCP）").tag("dhcp")
                    Text("手动配置静态 IP").tag("static")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(.primary)
                .disabled(busy)
            }
            .padding(.vertical, UI.rowPadding)

            Text(isStatic
                 ? "手动填写下方 IP、掩码与网关。如果当前插着网线，保存后将立刻重启 WAN 接口生效。"
                 : "由上级光猫或主路由自动分配 IP；如果当前插着网线，保存后将立刻重新获取地址。")
                .font(UI.label())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 10)
        }
    }

    // MARK: - 静态 IP

    private var addressCard: some View {
        CardPanel("静态 IP 设置", icon: "number") {
            field("IP 地址", text: $ip, placeholder: "192.168.1.10")
            CardRule()
            field("子网掩码", text: $mask, placeholder: "255.255.255.0")
            CardRule()
            field("默认网关", text: $gateway, placeholder: "192.168.1.1")
            CardRule()
            field("首选 DNS", text: $dns1, placeholder: "选填")
            CardRule()
            field("备用 DNS", text: $dns2, placeholder: "选填")
        }
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(UI.row())
                .frame(width: 78, alignment: .leading)
            TextField(placeholder, text: text)
                .font(.system(size: 14.5))
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .disabled(busy)
        }
        .padding(.vertical, UI.rowPadding)
    }

    // MARK: - 端口（只读）

    private var portCard: some View {
        let cableTag = info.wanDisabled ? "已停用" : (info.wanCable ? "已插网线" : "未插网线")
        let shownIP = !info.wanLiveIP.isEmpty ? info.wanLiveIP : (info.uplink == .wired ? info.uplinkIP : "")
        let shownGW = !info.wanLiveGateway.isEmpty ? info.wanLiveGateway : (info.uplink == .wired ? info.uplinkGateway : "")

        return CardPanel("WAN 口", icon: "cable.connector", trailing: cableTag) {
            HStack(alignment: .top, spacing: 12) {
                MetricCell(label: "端口", value: info.wanPort?.name ?? "—")
                MetricCell(label: "协商速率", value: info.bestPortLabel)
            }
            .padding(.vertical, UI.rowPadding)

            if !shownIP.isEmpty || !shownGW.isEmpty {
                CardRule()
                HStack(alignment: .top, spacing: 12) {
                    MetricCell(label: "当前地址", value: shownIP.isEmpty ? "—" : shownIP)
                    MetricCell(label: "网关", value: shownGW.isEmpty ? "—" : shownGW)
                }
                .padding(.vertical, UI.rowPadding)
            } else {
                Text(info.wanCable
                     ? "已插网线，保存设置将自动重启 WAN 口获取地址。"
                     : "WAN 口尚未插网线，配置已保存在路由器中，插线后自动生效。")
                    .font(UI.label())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 10)
            }
        }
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
        proto = info.wanProto == "static" ? "static" : "dhcp"
        ip = info.wanIP
        mask = info.wanMask
        gateway = info.wanGateway
        let servers = info.wanDNSServers
        dns1 = servers.first ?? ""
        dns2 = servers.count > 1 ? servers[1] : ""
    }

    private func save() async {
        guard !busy else { return }
        busy = true
        errorText = nil
        let dns = [dns1, dns2].map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let problem = await model.applyEthernetConfig(proto: proto,
                                                      ip: ip,
                                                      mask: mask,
                                                      gateway: gateway,
                                                      dns: dns)
        busy = false
        guard let problem else {
            model.notice = Notice(kind: .ok, title: "以太网设置已保存",
                                 detail: isStatic ? "静态 IP · \(ip)" : "自动获取（DHCP）")
            await model.forceFreshNetworkRefresh()
            refill()
            return
        }
        errorText = problem
    }
}
