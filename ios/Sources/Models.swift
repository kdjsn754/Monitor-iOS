import Foundation

enum OverviewModule: String, CaseIterable, Codable, Identifiable {
    case speed
    case hardware
    case flash
    case devices
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .speed: return "实时速度"
        case .hardware: return "硬件状态"
        case .flash: return "闪存"
        case .devices: return "连接设备"
        case .system: return "系统信息"
        }
    }

    var subtitle: String {
        switch self {
        case .speed: return "上下行速率与速度曲线"
        case .hardware: return "CPU、内存、温度与风扇"
        case .flash: return "已用与剩余空间"
        case .devices: return "DHCP 租约设备"
        case .system: return "主机、固件、内核与负载"
        }
    }

    var icon: String {
        switch self {
        case .speed: return "speedometer"
        case .hardware: return "thermometer.medium"
        case .flash: return "internaldrive"
        case .devices: return "laptopcomputer.and.iphone"
        case .system: return "info.circle"
        }
    }
}

/// 路由器网页后台的两种形态（v3.6.3）。
///
/// 以前只有一个「网页端口」，点「打开路由器网页后台」打到哪一页全看那一个数字：
/// GL 固件的 80 是官方后台，LuCI 一般在 8080，填了 80 就永远进不了 LuCI。
/// 现在两个端口分开存，按钮点开先选进哪一个。
enum RouterWebKind: String, CaseIterable, Identifiable {
    case official
    case luci

    var id: String { rawValue }

    var title: String {
        switch self {
        case .official: return "官方后台"
        case .luci: return "LuCI 后台"
        }
    }

    /// 浮层里那行小字：告诉用户这一项会打开哪个地址。
    func address(for profile: RouterProfile) -> String {
        let port = self == .official
            ? (profile.configuredOfficialPort ?? profile.officialPortValue)
            : (profile.configuredLuciPort ?? profile.webPortValue)
        return "\(profile.host):\(port)"
    }
}

struct RouterProfile: Codable, Identifiable, Equatable {
    var id = UUID()
    var label: String
    var host: String
    var port: Int
    var user: String
    /// **LuCI** 网页后台的端口。
    ///
    /// 字段名沿用 `webPort`：老配置里存的就是这个键，改名会让已保存的连接
    /// 全部丢端口。v3.6.3 起语义收窄成「只代表 LuCI」——官方后台的端口
    /// 单独存在下面的 `officialPort` 里，两个不再共用一个数字。
    var webPort: Int? = nil
    /// 官方（GL.iNet）网页后台的端口，nil = 80。
    ///
    /// 老配置里没有这个键（解码后是 nil），`loadProfiles()` 会把旧的
    /// `webPort` 搬过来一次——见那里的迁移注释。
    var officialPort: Int? = nil
    /// v3.8.2+ 标记连接是否已明确配置网页端口（区分“用户刻意留空”与“老配置缺省”）。
    /// 老版本保存的配置解码后为 nil，迁移一次后置为 true。
    var portsExplicit: Bool? = nil

    var title: String { label.isEmpty ? host : label }
    var subtitle: String { "\(user)@\(host):\(port)" }

    /// 用户显式配置的有效官方网页端口（留空或无效时返回 nil）。
    var configuredOfficialPort: Int? {
        guard let officialPort, (1...65535).contains(officialPort) else { return nil }
        return officialPort
    }

    /// 用户显式配置的有效 LuCI 网页端口（留空或无效时返回 nil）。
    var configuredLuciPort: Int? {
        guard let webPort, (1...65535).contains(webPort) else { return nil }
        return webPort
    }

    /// 已配置的网页后台列表（按官方、LuCI 顺序）：
    /// - 新配置（`portsExplicit == true`）：只包含用户实际填写了端口的后台，支持只填一项或两项都留空。
    /// - 老配置（`portsExplicit == nil`）：沿用老逻辑，默认两项都可用，由缺省端口兜底。
    var configuredWebKinds: [RouterWebKind] {
        if portsExplicit == true {
            var kinds: [RouterWebKind] = []
            if configuredOfficialPort != nil { kinds.append(.official) }
            if configuredLuciPort != nil { kinds.append(.luci) }
            return kinds
        }
        return [.official, .luci]
    }

    /// LuCI 端口，缺省 8080 —— GL 固件把官方后台占在 80，LuCI 通常挪到 8080。
    var webPortValue: Int {
        configuredLuciPort ?? 8080
    }

    /// 官方后台端口，缺省 80。
    var officialPortValue: Int {
        configuredOfficialPort ?? 80
    }
}

struct DeviceInfo: Identifiable, Equatable {
    let id = UUID()
    var ip: String
    var mac: String
    var name: String
    /// 是否真的还在线。
    ///
    /// `/tmp/dhcp.leases` 只是「租出去过」的记录，租期默认 12 小时，
    /// 设备关机后租约照样在文件里躺着——以前拿它当在线名单，
    /// 于是关掉的手机、搬走的笔记本永远显示「在线」。
    /// 现在这条由 ARP / 邻居表 / WiFi 关联表三处交叉得出，租约只负责名字。
    var online: Bool = true

    static func == (lhs: DeviceInfo, rhs: DeviceInfo) -> Bool {
        lhs.ip == rhs.ip
            && lhs.mac == rhs.mac
            && lhs.name == rhs.name
            && lhs.online == rhs.online
    }
}

struct OverviewStats: Equatable {
    var cpu: Double = 0
    var memoryUsed: UInt64 = 0
    var memoryTotal: UInt64 = 0
    var download: Double = 0
    var upload: Double = 0
    var sessionDownload: Double = 0
    var sessionUpload: Double = 0
    var uptime: Double = 0
    var load: Double = 0
    var load5: Double = 0
    var load15: Double = 0
    var temperature: Double?
    var fanRPM: Double?
    /// 风扇转速占比（0–100），由 `cooling_device` 的 `cur_state / max_state` 换算。
    ///
    /// 概览页的「低速 / 中速 / 高速」只看这个值，不再看 rpm：各机型风扇满转
    /// 从 2000 到 5000 转都有，写死 1200 / 2400 两档对谁都对不上——3000 转的
    /// 机器永远进不了「高速」，5000 转的机器刚过半就已经满格了。
    /// v4.3.9：`pwm <= 0` 的「静止」判定在 `OverviewView` 里还要看 `fanRPM` 是否已归零，
    /// 转速仍为正时按「低速」显示，避免出现「静止 909 RPM」。
    var fanPWM: Int?
    var wanDevice = ""
}

struct RouterInfo: Equatable {
    var hostname = ""
    var model = ""
    var architecture = ""
    var firmware = ""
    var kernel = ""
    var cpuCores = 0
}

/// 当前在用的上网方式。
///
/// 官方 App（`intl_zh.arb` 的 `internet_*` 一组）就是这四类：
/// 中继 / 以太网 / 蜂窝 / 热点共享。这台 MT3600BE 没有 Modem 口，
/// 所以只保留前两类 + 「未联网」——多列两个永远不可能出现的方式只会误导。
enum UplinkKind: String {
    case none
    case wired
    case repeater
    /// 手机 USB 热点共享（v3.2.2）。
    ///
    /// 和「中继 / 以太网」并列的第三条出口：路由器上是一个 `network.tethering` 接口，
    /// 出口网卡是挂在 USB 总线上的那张（这台是 `usb0`）。**和插 SIM 卡的 USB Modem
    /// 不是一回事**——那条是 `cellular.modem` 管的 `wwan`，这条是手机把它的网络
    /// 用数据线分给路由器。官方 App 的 Internet 页也是四类并列
    /// （`internet_*` 那组：repeater / cable / modem / tethering）。
    case tethering

    var title: String {
        switch self {
        case .none: return "未联网"
        case .wired: return "以太网"
        case .repeater: return "中继"
        case .tethering: return "热点共享"
        }
    }
}

/// 网络页的一整块数据（v2.6.5 起，v2.6.8 按官方 App 的字段补齐，
/// v2.8.0 补实时速率 / 累计流量 / 连接数 / 保留 IP）。
///
/// 只读采集；写操作在 `AppModel` 里另起一组（v2.7.0 起）。
struct NetworkInfo: Equatable {
    /// 第一次采集回来之前为 false，界面据此把数值位置先占住（避免卡片长高再缩回）。
    var loaded = false

    // ---- 出口：哪一个接口真在联网 ----
    //
    // 这台机器（2026-11-15 实机）WAN 口根本没插线，上网走的是 5G 中继 `apclii0`。
    // v2.6.7 只认 `network.interface.wan`，于是整页显示「未连接」——这就是
    // 用户说的「数据有问题」。现在按默认路由的 dev 认领出口，中继也能正确显示。
    var uplink: UplinkKind = .none
    var uplinkProto = ""
    var uplinkIP = ""
    var uplinkGateway = ""
    var uplinkDNS: [String] = []
    var uplinkUptime: Double = 0
    var uplinkIfname = ""

    // ---- 中继上游（只有 uplink == .repeater 时有值）----
    var upstreamSSID = ""
    var upstreamSignal = 0
    var upstreamNoise = 0
    var upstreamRate = ""
    var upstreamChannel = ""
    var upstreamWidth = ""

    /// 实时速率（字节/秒），来自 `gl-clients get_wan_speed`。
    var rxSpeed: Double = 0
    var txSpeed: Double = 0

    /// 出口网口自开机以来的累计流量（字节），读 `/sys/class/net/<dev>/statistics`。
    /// 重启路由器会归零——这是网口计数器的性质，不是我把数算丢了。
    var wanRxTotal: Double = 0
    var wanTxTotal: Double = 0

    /// 当前 NAT 会话数（`/proc/net/nf_conntrack` 行数）。官方 App 的网络页也报这个。
    var connections = 0

    /// 物理 WAN 口插没插线（和「是否在用」无关：中继时它可能空着）。
    var wanCable = false
    /// `network.wan.disabled == "1"`（接口是否被停用）。
    var wanDisabled = false
    /// `network.wwan.disabled == "1"`。
    var wwanDisabled = false
    /// `network.interface.wan` 当前是否真的拿到地址/已启动（哪怕默认路由在中继上也能看到）。
    var wanUp = false
    var wanLiveIP = ""
    var wanLiveGateway = ""

    // ---- 以太网（WAN 口）的**配置**，不只是状态 ----
    //
    // 官方 App 把以太网的「怎么拿地址」做成一整页（`ethernet_settings_page.dart` /
    // `ethernet_protocol_set_page.dart`）：DHCP 或手动配置静态 IP，再填 IP / 掩码 /
    // 网关 / DNS。我们以前只读状态、不给改，用户说「其他几个模式没参考官方改」。
    // 这台机器的固件里 `/lib/netifd/proto/` 没有 `pppoe.sh`，所以只有这两档。
    /// `network.wan.proto`：`dhcp` / `static`。
    var wanProto = "dhcp"
    var wanIP = ""
    var wanMask = ""
    var wanGateway = ""
    /// `network.wan.dns`，uci 里是空格分隔的一串。
    var wanDNS = ""

    /// 以太网怎么拿地址，官方那两档（`internet_DHCPTip` / `internet_manuallySetStaticIP`）。
    var wanProtoLabel: String { wanProto == "static" ? "静态 IP" : "DHCP" }

    /// 当前中继正在占用的频段（`"2.4"` / `"5"` / `"6"`，非中继为空）。
    var repeaterLockedBand: String {
        guard uplink == .repeater else { return "" }
        let raw = repeater.lockBand.lowercased()
        if raw.hasPrefix("2") { return "2.4" }
        if raw.hasPrefix("5") { return "5" }
        if raw.hasPrefix("6") { return "6" }
        let repBand = repeater.band.lowercased()
        if repBand.hasPrefix("2") { return "2.4" }
        if repBand.hasPrefix("5") { return "5" }
        if repBand.hasPrefix("6") { return "6" }
        if repeater.channel > 0 { return repeater.channel > 14 ? "5" : "2.4" }
        let chDigits = upstreamChannel.replacingOccurrences(of: "CH", with: "")
            .trimmingCharacters(in: .whitespaces)
        if let channel = Int(chDigits), channel > 0 {
            return channel > 14 ? "5" : "2.4"
        }
        return ""
    }

    /// 该频段是否因中继占用而锁定信道、频宽与 DFS。
    func isRepeaterLocked(band: String) -> Bool {
        !repeaterLockedBand.isEmpty && band == repeaterLockedBand
    }

    /// 静态 IP 的三个必填项齐不齐。缺一个就保存不了——官方也是这三项必填。
    var wanStaticComplete: Bool {
        !wanIP.isEmpty && !wanMask.isEmpty && !wanGateway.isEmpty
    }

    /// DNS 串拆成数组（`1.1.1.1 8.8.8.8` → 两条）。
    var wanDNSServers: [String] {
        wanDNS.split(whereSeparator: { $0 == " " || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    // ---- 局域网 ----
    var lanIP = ""
    var lanMask = ""
    var dhcpStart = ""
    var dhcpLimit = ""
    var dhcpLease = ""
    var leaseCount = 0

    /// 点分十进制子网掩码（如 `"24"` → `"255.255.255.0"`）。
    var lanMaskText: String {
        let raw = lanMask.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "—" }
        if raw.contains(".") { return raw }
        guard let prefix = Int(raw), (0...32).contains(prefix) else { return raw }
        let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << (32 - prefix))
        return "\((mask >> 24) & 0xFF).\((mask >> 16) & 0xFF).\((mask >> 8) & 0xFF).\(mask & 0xFF)"
    }

    /// 子网标签（如 `"192.168.8.0/24"`）。
    var lanSubnetLabel: String {
        let ip = lanIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return "—" }
        let raw = lanMask.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix: Int? = {
            if let p = Int(raw), (0...32).contains(p) { return p }
            let octets = raw.split(separator: ".").compactMap { UInt32($0) }
            guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return nil }
            let val = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
            return (0...32).first { p in
                let m: UInt32 = p == 0 ? 0 : (~UInt32(0) << (32 - p))
                return m == val
            }
        }()
        guard let prefix else { return ip }
        let octets = ip.split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return "\(ip)/\(prefix)" }
        let ipVal = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
        let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << (32 - prefix))
        let net = ipVal & mask
        return "\((net >> 24) & 0xFF).\((net >> 16) & 0xFF).\((net >> 8) & 0xFF).\(net & 0xFF)/\(prefix)"
    }

    var bands: [WifiBandInfo] = []
    /// 无线四组（v3.0.0）：主 / 访客 / IoT / 多链路。网络页「无线」那几张卡读它。
    var wifiGroups: [WifiNetGroup] = []
    /// 驱动里有没有 MLO 段（`wireless.mld0`）。没有就不画多链路那张卡。
    var mloSupported = false
    var ports: [NetPortInfo] = []
    var clients: [NetClient] = []

    /// 中继的配置与状态（v2.9.1 起）。二级页「上网」用的就是它。
    var repeater = RepeaterInfo()

    /// 黑名单里的 MAC（大写）。用来把「阻止入网」的状态画到设备行上；
    /// 数据来自 `uci show gl-black_white_list`，与内核那层走的是同一份配置。
    var blockedMACs: [String] = []

    /// DHCP 保留地址：MAC（大写）→ IP。来自 `uci show dhcp` 的每个 `host` 段。
    /// 设备的「保留 IP」开关读这里，写完也能立刻核对，不看缓存。
    var reservedIPs: [String: String] = [:]

    /// 出口对应的 netifd 接口名：中继是 `wwan`，有线是 `wan`。断线重连要按名字调 `ifup`。
    var uplinkInterface: String {
        switch uplink {
        case .repeater: return "wwan"
        case .wired: return "wan"
        case .tethering: return "tethering"
        case .none: return "wan"
        }
    }

    var onlineClients: [NetClient] { clients.filter(\.online) }
    var offlineClients: [NetClient] { clients.filter { !$0.online } }
    var wifiClients: Int { bands.reduce(0) { $0 + $1.clients } }

    /// 在线设备按接入方式拆开：无线几台、网线几台。
    /// 官方 App 的客户端卡也是这么分的（`gl-clients status` 的 wireless_total / cable_total）。
    var onlineWireless: Int { onlineClients.filter { $0.iface != "有线" }.count }
    var onlineWired: Int { onlineClients.filter { $0.iface == "有线" }.count }

    /// 拓扑三片叶子各自的「通不通」。
    var uplinkOK: Bool { uplink != .none }
    var wifiOK: Bool { bands.contains { $0.up && $0.ssidOn } }

    /// WAN 那一个网口；认不出来时为 `nil`。
    var wanPort: NetPortInfo? { ports.first { $0.role == "WAN" } }

    /// **以太网出口通不通 = WAN 口自己有没有链路。**
    ///
    /// 以前写的是 `ports.contains { $0.up }`，即「随便哪个网口 up 就算通」。
    /// 这台机器的 LAN 口插着设备（eth1，carrier=1 / 1000M），WAN 口（eth0）
    /// 空着，于是网络页写着「已连接」「协商速率 1G」——用户 2026-11-15 的截图，
    /// 原话「我 wan 口都没有接」。端口角色由 `role` 分辨，只认 WAN 那一个。
    var wiredOK: Bool { wanPort?.up ?? false }

    /// 出口那一行最要紧的两个事实：走什么方式、上级地址。
    var uplinkLabel: String {
        switch uplink {
        case .none:
            return "未联网"
        case .repeater:
            return upstreamSSID.isEmpty ? "中继" : "中继 · \(upstreamSSID)"
        case .wired:
            return uplinkIP.isEmpty ? "以太网" : "以太网 · \(uplinkIP)"
        case .tethering:
            // 名字用手机型号（`Xiaomi 14`），读数时比「热点共享」四个字有用得多。
            let name = repeater.usbUplink?.label ?? ""
            let head = name.isEmpty ? "热点共享" : name
            return uplinkIP.isEmpty ? head : "\(head) · \(uplinkIP)"
        }
    }

    /// **WAN 口**的协商速率（2.5G / 1G / 100M）。没插线、读不到时是「—」。
    ///
    /// 以前取「所有端口里最快的那个」：LAN 口接着千兆设备、WAN 空着，也算出 1G，
    /// 和上面「已连接」一起把用户骗了一次（2026-11-15 截图）。速率是某一根线的
    /// 属性，只能取那根线自己。
    var bestPortLabel: String {
        Self.speedLabel(wanPort?.speed ?? 0)
    }

    /// 局域网这一侧的网口（除 WAN 之外的都是 LAN）。
    ///
    /// **拓扑图那片「有线」叶子说的是这一侧**（网线接了几台设备、跑多少速率），
    /// 跟「以太网出口」是两件事：WAN 口可以空着，同时 LAN 口接着一台千兆设备。
    /// v2.9.2 把两件事混成了一个 `wiredOK`，于是拓扑上「有线」写着「未连接」、
    /// 底下却又写「1 个端口」——用户 2026-11-15 说「有线显示逻辑还是有问题」就是这个。
    var lanPorts: [NetPortInfo] { ports.filter { $0.role != "WAN" } }
    var lanUpPorts: [NetPortInfo] { lanPorts.filter(\.up) }
    /// 有线侧有没有设备插着（任意一个 LAN 口有链路）。
    var lanOK: Bool { !lanUpPorts.isEmpty }
    /// 有线侧在用的最高协商速率（多口取最快的那根线）。
    var lanSpeedLabel: String { Self.speedLabel(lanUpPorts.map(\.speed).max() ?? 0) }

    static func speedLabel(_ speed: Int) -> String {
        guard speed > 0 else { return "—" }
        if speed >= 2500 { return "2.5G" }
        if speed >= 1000 { return "1G" }
        return "\(speed)M"
    }

    var protoLabel: String {
        switch uplinkProto {
        case "dhcp": return "DHCP"
        case "pppoe": return "PPPoE"
        case "static": return "静态"
        case "": return uplink == .none ? "—" : "已连接"
        default: return uplinkProto.uppercased()
        }
    }
}

/// 上网方式。官方 App 的 Internet 页顶部就是这三个页签：
/// `internet_repeater` 中继 / `internet_ethernet` 以太网 / `internet_cellular` 蜂窝网络。
/// 官方网页端也是同样的三块（`www/i18n/gl-sdk4-ui-internet.zh-cn.json` 的
/// `repeater` / `cable` / `modem` 三组）。
enum UplinkMode: String, CaseIterable, Identifiable {
    case wired
    case repeater
    case tethering
    case cellular

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wired: return "以太网"
        case .repeater: return "中继"
        case .tethering: return "热点共享"
        case .cellular: return "蜂窝"
        }
    }

    var icon: String {
        switch self {
        case .wired: return "cable.connector"
        case .repeater: return "wifi"
        case .tethering: return "personalhotspot"
        case .cellular: return "antenna.radiowaves.left.and.right"
        }
    }
}

/// 一个选项（标签 + 存进 uci 的值）。
struct RepeaterChoice: Identifiable, Equatable {
    var label: String
    var value: String
    var id: String { value }
}

/// 挂在 USB 上的网络设备（手机「USB 热点共享」）。
///
/// 路由器内核里会多出一个网卡（这台机器叫 `usb0`），它的 `device` 指向 USB 总线，
/// 往上两级能读到厂商与型号（实机：`Xiaomi` / `Xiaomi 14`）。
/// **有设备 ≠ 已连上**：手机没点「USB 网络共享」、或路由器这边还没 `ifup tethering` 时，
/// 网卡在、但没有载波、也没有 IPv4——官方网页那页这时给的是「连接」按钮。
struct UsbUplink: Equatable {
    /// 网卡名，实机是 `usb0`（另有 `rndis0` / `ecm0` 这类叫法）。
    var name = ""
    /// 厂商，读不到是空串。
    var manufacturer = ""
    /// 型号，读不到是空串。
    var product = ""
    /// 已经拿到 IPv4（= 这条路真的通了）。
    var ip = ""

    var connected: Bool { !ip.isEmpty }

    /// 界面上一行里用的名字：型号优先，退到厂商，再退到网卡名。
    var label: String {
        if !product.isEmpty { return product }
        if !manufacturer.isEmpty { return manufacturer }
        return name
    }
}

/// 中继（无线中继）的配置与状态。
///
/// **数据只走官方通道**（见 `开发交接.md` 3.0）：配置读 `uci show repeater`，
/// 状态读 `ubus call repeater status`，周边 Wi-Fi 读 `ubus call repeater surveys`。
/// 字段名照官方来：
/// - `allow_change`（允许切换至其它已保存网络）→ `repeater.@main[0].auto`，
///   官方是三态：**0 不切换 / 1 自动切换 / 2 仅没网自动切换**；
/// - `lock_band`（频段选择）→ `repeater.@main[0].lock_band`，空 = 自动；
/// - `enable_disguise`（启用伪装）→ `repeater.@network[*].disguise`；
/// - `allow_auto_portal`（自动启用公共热点认证模式）→ `repeater.@network[*].auto_portal`；
/// - MAC 模式 → `repeater.@network[*].macaddr`，前缀 `r,` 随机 / `c,` 克隆。
struct RepeaterInfo: Equatable {
    /// 中继整体开关（`repeater.@main[0].disabled` 取反）。
    var enabled = false
    /// 正在连的上级网络名。
    var ssid = ""
    /// 上级网络密码。只在编辑页回填，界面上不显示。
    var key = ""
    /// 锁定的 BSSID（`repeater.@network[*].bssid`）。
    var bssid = ""
    /// MAC 模式：`random` 随机 / `clone` 克隆 / `default` 出厂。
    var macMode = "default"
    var macAddress = ""
    /// 启用伪装：路由器伪装成客户端设备的同款设备。
    var disguise = false
    /// 自动启用公共热点认证模式。
    var autoPortal = false
    /// 切换模式：0 不切换 / 1 自动切换 / 2 仅没网自动切换。
    var switchMode = 1
    /// 智能重连（`repeater.@main[0].smart_reconnect`）。
    var smartReconnect = false
    /// 频段选择：`2g` / `5g` / `6g`，空字符串 = 自动。
    var lockBand = ""
    /// 连接状态（`connected` / `connecting` …）。
    var state = ""
    /// 上游信号（dBm）。
    var signal = 0
    var channel = 0
    var band = ""
    /// 正在连的那个 AP 的 BSSID。
    var currentBSSID = ""
    /// 来自中继的 DNS（官方 App 的 `dns_dnsFromRepeater`）。
    var dns: [String] = []
    /// 已保存的网络（`repeater.@network[*]`）。
    var saved: [RepeaterSavedNetwork] = []
    /// 有没有插 USB Modem（蜂窝模式能不能用）。
    var modemPresent = false
    /// 挂在 USB 上的网络设备——手机「USB 热点共享」走的就是这条。
    ///
    /// 和 `modemPresent` 是**两件事**：Modem 是插 SIM 卡的 4G/5G 棒（`cellular.modem`
    /// 的 `modems` 非空），热点共享是手机用数据线把它的网络分给路由器（内核里多出
    /// 一个 `usb0` 这样的网卡，厂商自报 RNDIS/NCM）。2026-11-18 用户插着小米 14 开了
    /// 热点共享，界面却写「没有检测到 USB Modem」——因为以前只问了前者。
    var usbUplink: UsbUplink?

    var connected: Bool { state == "connected" }

    /// 自动切换已保存网络（`repeater.@main[0].auto != 0`）。
    var autoSwitch: Bool { switchMode != 0 }

    /// 频段选择的几个档：自动 / 2.4G / 5G / 6G。
    var bandChoices: [RepeaterChoice] {
        [RepeaterChoice(label: "自动", value: ""),
         RepeaterChoice(label: "2.4G", value: "2g"),
         RepeaterChoice(label: "5G", value: "5g"),
         RepeaterChoice(label: "6G", value: "6g")]
    }

    /// MAC 模式选项（默认出厂 / 随机 / 手动；已有克隆模式时兼容保留显示）。
    var macModeChoices: [RepeaterChoice] {
        [RepeaterChoice(label: "出厂", value: "default"),
         RepeaterChoice(label: "随机", value: "random"),
         RepeaterChoice(label: "手动", value: "manual")]
    }

    /// 生成合法的本地管理单播随机 MAC 地址（如 `02:A3:4C:11:22:33`）。
    static func randomLocalMAC() -> String {
        var bytes = (0..<6).map { _ in UInt8.random(in: 0...255) }
        bytes[0] = (bytes[0] & 0xFE) | 0x02
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// 校验并规范化标准 6 字节冒号分隔 MAC 地址。
    static func normalizedMAC(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        for part in parts {
            guard part.count == 2, UInt8(part, radix: 16) != nil else { return nil }
        }
        return parts.map { $0.uppercased() }.joined(separator: ":")
    }
}

/// 一条已保存的中继网络（`repeater.@network[*]`）。
struct RepeaterSavedNetwork: Identifiable, Equatable {
    var ssid = ""
    var bssid = ""
    var key = ""
    /// 是不是当前正在用的那一条（`selected='1'`）。
    var selected = false

    /// 同名的网络可能存了好几条（不同 BSSID），所以 id 要带上 BSSID 才不会撞。
    var id: String { "\(ssid)|\(bssid)" }
}

/// 扫描到的一个周边 Wi-Fi（`ubus call repeater surveys` 的一条）。
struct RepeaterSurvey: Identifiable, Equatable {
    var ssid = ""
    var bssid = ""
    /// dBm
    var signal = 0
    /// `2g` / `5g` / `6g`
    var band = ""
    var channel = 0
    /// 是否加密（官方叫「安全性」）。
    var secured = false

    var id: String { "\(ssid)|\(bssid)|\(band)\(channel)" }

    var bandLabel: String {
        switch band {
        case "2g": return "2.4G"
        case "5g": return "5G"
        case "6g": return "6G"
        default: return ""
        }
    }
}

/// 一台客户端（`ubus call gl-clients list` 的一条）。
///
/// **v2.8.1 起这一整块只认官方数据**（用户要求）：名单、名称、IP、接入方式、
/// 实时速率、累计流量、在线状态来自 `gl-clients list`；别名与设备类型来自
/// `gl-client` 的 UCI 配置；拦截状态来自 `gl-black_white_list`。不再抓 iwinfo
/// 关联表、也不再读 `/tmp/dhcp.leases`——那是 LuCI 那一套，随机 MAC 一变就跟
/// 官方列表对不上（本机实测：官方是 9C:…:0D，关联表是 9E:…:8D）。
///
/// 名称顺序：`gl-client.alias`（用户在官方 App 里改的）→ 官方 `name` → IP
/// （`displayName` 兜底）。v3.3.2 起不再做「同名就丢弃」：网页后台读的是同一份
/// `name`（rpc 模块 `clients.get_list`）且不去重，我们照原样用才能跟后台一致。
struct NetClient: Identifiable, Equatable {
    var mac = ""
    /// 最终上屏的名字（已经按上面顺序算好，解析时就填进来）。
    var name = ""
    /// 用户在官方 App 里设的别名；编辑页回填用，空字符串表示没设过。
    var alias = ""
    var ip = ""
    /// `2.4G` / `5G` / `6G` / `有线`
    var iface = ""
    /// 官方列表给的接入口名（`rai0` / `ra1` / `wlan3`）。比 `iface` 那三个粗标签精确，
    /// 数某个频段有多少台时按它对——HaLow（`wlan3`）这种 `iface` 认不出来的也能算进去。
    /// 旧固件没这个字段时留空，退回按 `iface` 比。
    var dev = ""
    /// 这台设备挂在哪个网络：`main` / `guest` / `iot` / `vlan` / `mlo`。
    ///
    /// 取自 `gl-clients` 的 `iface` 后缀（`2.4G_Iot` → `iot`、`5G_Guest` → `guest`）。
    /// GL-MT3600BE 4.9.0 的 `gl-clients list` **没有 `dev`**，而 `iface` 又被界面
    /// 归一成「2.4G / 5G」这种粗标签，只剩后缀能分清访客 / IoT / 主网——
    /// 以前主网络把 IoT 设备算进「在线终端」就是这么来的。
    var netTag = "main"
    var online = false
    var totalRx: Double = 0
    var totalTx: Double = 0
    /// 实时速率（字节/秒），`gl-clients` 的 `rx` / `tx`。离线时为 0。
    var rxSpeed: Double = 0
    var txSpeed: Double = 0
    /// 官方 App 判的设备类型（`gl-client.class`）：`phone` / `laptop` / `television`…
    /// 空表示官方还没归类。
    var deviceClass = ""
    /// 已加入黑名单（`gl-black_white_list`），当前不允许访问网络。
    /// 由 `uci show gl-black_white_list` 的 MAC 列表判定，不看缓存，写完立刻能核对。
    var blocked = false
    /// 当前绑定的保留地址（`dhcp` 的 host 段），空表示没绑。
    var reservedIP = ""

    var id: String { mac.isEmpty ? name + ip : mac }

    /// 名字是手机自己报的，经常是空的或者一排 `*`，那就退到 IP 尾号。
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty && trimmed != "*" { return trimmed }
        if !ip.isEmpty { return ip }
        return mac.uppercased()
    }

    var trafficLabel: String {
        let total = totalRx + totalTx
        guard total > 0 else { return "—" }
        return formatBytes(total)
    }

    /// 实时速率那一栏：`↓ 12 KB/s`；两头都是 0（离线、或者这一拍没流量）就不显示。
    var rateLabel: String {
        guard online, rxSpeed + txSpeed >= 1 else { return "" }
        return "↓ \(formatBytes(rxSpeed))/s"
    }

    /// 详情页的两个方向速率，离线或没流量时给「—」。
    var downRateLabel: String {
        guard online, rxSpeed >= 1 else { return "—" }
        return "\(formatBytes(rxSpeed))/s"
    }
    var upRateLabel: String {
        guard online, txSpeed >= 1 else { return "—" }
        return "\(formatBytes(txSpeed))/s"
    }

    var wired: Bool { iface == "有线" }

    /// 设备类型的中文名。原始值与文案照**官方 App 那份「设备类型」弹窗**
    /// （用户 2026-11-23 截图：默认 / 手机 / 笔记本 / 可穿戴设备 / 电脑 / 平板电脑 /
    /// 相机 / 打印机 / 音响 / 电视 / 游戏机 / 网关 / 智能家电 / NAS / 服务器 / 交换机）。
    ///
    /// 以前抄的是固件网页端语言包的旧文案——「笔记本电脑 / 台式电脑 / 摄像头 / 电视机」，
    /// 而且只有 13 项、没有 NAS 与服务器。用户在官方 App 里能给设备设 NAS / 服务器，
    /// 我们这边没有对应的项，只能显示成「未知」。
    var classLabel: String {
        ClientClass(stored: deviceClass)?.title ?? "默认"
    }

    /// 图标不在这里给：那一列统一走 `DeviceGlyph`（自绘线条），
    /// 免得 SF Symbols 里实心 / 线框混在一列里（见 `DeviceGlyph` 文件头）。
}

/// 官方固件支持的设备类型。
///
/// **rawValue 必须和官方 App 写进 `/etc/config/gl-client` 的 `class` 完全一致，
/// 不能直接拿中文名对应的英文单词猜**（v3.3.9 修）。依据：官方 APK
/// `assets/flutter_assets/lib/l10n/intl_zh.arb` 里 16 个类型的键名，以及
/// `lib/arm64-v8a/libapp.so` 里实际出现的驼峰值：
/// `client_gamepad` → `gamepad`、`client_router` → `router`、
/// `client_homeAppliances` → `homeAppliances`。
/// 我们以前写的是 `games` / `gateway` / `smart_appliances`，官方一个都不认——
/// 用户在 App 里改完类型，官方软件那边就识别不了（2026-11-25 用户报）。
/// 其余 13 项官方键名和 rawValue 本来就是同一个词，不用改。
///
/// 中文名与顺序照官方 App 那个「设备类型」三列九宫格（2026-11-23 用户截图核对，16 项）。
/// 旧版这里只有 13 项、文案也旧，所以官方设成 NAS / 服务器的设备在这边显示「未知」。
enum ClientClass: String, CaseIterable {
    /// 「默认」：交给路由器按 MAC 自己判。官方列表排第一，也是没归类时的显示。
    case auto = "default"
    case phone
    case laptop
    case watch
    case computer
    case pad
    case camera
    case printer
    case sound
    case television
    // v3.3.10：写入值以官方 App 实测为准。
    // v3.3.9 曾按 language pack 的 key 后缀猜成 gamepad / router / homeAppliances，
    // 真机验证这三种都不是 UCI 里实际写入的值（官方 App 把 iPhone 改成「智能家电」
    // 后写进 gl-client.class 的是 smartappliances），故改回官方接受的值。
    //
    // v3.3.11 补上权威出处：路由器网页后台的前端包里有一张 `clientTypes` 表
    // （`/www/js/app.*.js`，解压后搜 `clientTypes`），15 项 value 是
    // computer / phone / pad / camera / watch / laptop / printer / sound /
    // television / **smartappliances** / **games** / **gateway** / nas / server / switch。
    // 注意 label 和 value 不是一回事：智能家电那项 label 是 `smart_appliances`（i18n 键）、
    // value 才是 `smartappliances`。图标名直接由 value 拼成 `icon-<value>`，
    // iconfont 里有 icon-smartappliances / icon-games / icon-gateway 三个字形。
    // 也就是说这三个值**没有任何映射差异**，网页后台拿到就能显示；
    // 表里同样**没有 default**，所以「默认」要删属性而不是写值（见 setClientClass）。
    case games = "games"
    case gateway = "gateway"
    case smartAppliances = "smartappliances"
    case nas
    case server
    case networkSwitch = "switch"

    var title: String {
        switch self {
        case .auto: return "默认"
        case .phone: return "手机"
        case .laptop: return "笔记本"
        case .watch: return "可穿戴设备"
        case .computer: return "电脑"
        case .pad: return "平板电脑"
        case .camera: return "相机"
        case .printer: return "打印机"
        case .sound: return "音响"
        case .television: return "电视"
        case .games: return "游戏机"
        case .gateway: return "网关"
        case .smartAppliances: return "智能家电"
        case .nas: return "NAS"
        case .server: return "服务器"
        case .networkSwitch: return "交换机"
        }
    }

    /// 从 `gl-client.class` 读出来的原始值。
    ///
    /// 老固件/老 App 会把没认出来的设备写成 `unknown`（本机那台「COKIT智能电热蚊香」
    /// 就是），官方显示成「默认」；另外历史上还出现过驼峰、单数等几种写法，
    /// 都在这里归一到同一项，免得又冒出一个「未知」。
    ///
    /// v3.3.9 曾把写入值猜成 `gamepad` / `router` / `homeAppliances`，v3.3.10 按
    /// 官方 App 实测改回 `games` / `gateway` / `smartappliances`。下面别名把
    /// 历史上出现过的写法全收进来，路由器上已有的记录照旧认得出来。
    init?(stored raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { self = .auto; return }
        // 先按原样匹配，再试小写；别名里保留历史大小写写法。
        if let exact = ClientClass(rawValue: trimmed) { self = exact; return }
        let key = trimmed.lowercased()
        if let exact = ClientClass(rawValue: key) { self = exact; return }
        switch key {
        case "unknown", "none", "other", "others", "auto": self = .auto
        case "smartappliances", "smart_appliances", "smart_appliance", "homeappliances",
             "home_appliances", "appliance", "appliances": self = .smartAppliances
        case "games", "gamepad", "console", "game_console": self = .games
        case "gateway", "router": self = .gateway
        case "tablet": self = .pad
        case "desktop", "pc": self = .computer
        case "wearable": self = .watch
        case "tv": self = .television
        case "speaker": self = .sound
        case "storage", "nas_server": self = .nas
        case "switcher", "networkswitch", "network_switch": self = .networkSwitch
        default: return nil
        }
    }

    /// 选择器里的排列顺序，照官方 App 的三列九宫格逐行读：
    /// 默认 / 手机 / 笔记本 · 可穿戴设备 / 电脑 / 平板电脑 · 相机 / 打印机 / 音响 ·
    /// 电视 / 游戏机 / 网关 · 智能家电 / NAS / 服务器 · 交换机。
    /// `allCases` 是声明顺序，直接用会显得像随手排的。
    static var pickerOrder: [ClientClass] {
        [.auto, .phone, .laptop, .watch, .computer, .pad,
         .camera, .printer, .sound, .television, .games, .gateway,
         .smartAppliances, .nas, .server, .networkSwitch]
    }
}

/// 一个 Wi-Fi 频段（一个 radio 一行）。
///
/// **v2.6.6 把「靠频率反推频段」删掉了**：MT3600BE 是 MT7993 + MTK 私有驱动，
/// 没有 `phy80211` 链接，`iw dev` 读不到任何东西（v2.6.5 整张无线卡是空的就栽在这）。
/// 现在频段直接取 UCI 的 `wireless.radioX.band`（`2g` / `5g`），这是配置面的事实，
/// 不依赖驱动实现；取不到时再按接口名前缀判（MTK 固定 ra=2.4G、rai=5G、rax=6G）。
struct WifiBandInfo: Identifiable, Equatable {
    var ifname = ""
    /// `2.4` / `5` / `6`，不带单位，显示时拼 "GHz"。
    var band = ""
    var ssid = ""
    var channel = 0
    /// 频宽，只存数字（`40` / `160`），显示时加 M。
    var width = ""
    var clients = 0
    /// 这个 radio 是否开着（UCI `disabled=1` 为关）。
    var up = false
    /// 主 SSID 是否在广播（`wireless.<主接口>.disabled`）。关掉主 SSID 但留着
    /// 访客 / IoT / MLO 网络是常见操作，两种情况都要能说清。
    var ssidOn = true
    /// `WPA3 混合` / `WPA2` / `无密码`
    var encryption = ""
    /// 发射功率，dBm；0 表示没读到。
    var txPower = 0
    /// 同一 radio 上除主 SSID 之外的网络个数（访客 / IoT / MLO）。
    var extraNets = 0

    // ---- 下面几个只有编辑 Wi-Fi 时才用得到（v2.7.0 起这一页可写）----

    /// 主 SSID 的 UCI 段名（`ra0` / `rai0`）。改名称、密码、开关都写这一段。
    var section = ""
    /// 所属 radio 的 UCI 段名（`MT7993_1_2`）。信道 / 频宽 / 功率写这一段。
    var radio = ""
    /// 当前密码（UCI `key`）；编辑页要回填。读不到就是空，界面上留空表示「不改密码」。
    var key = ""
    /// SSID 是否隐藏（`hidden=1`）。
    var hidden = false
    /// 成员是否用随机 BSSID（`random_bssid=1`）。官方默认开，关掉就是固定 MAC。
    var randomBSSID = true
    /// 这一条 `wifi-iface` 是否「已初始化」（UCI `init=1`，或它本身在广播）。
    ///
    /// GL 固件在 `/etc/config/wireless` 里预置了访客 / IoT 的模板段，`disabled=1` 但段一直在。
    /// 只看「段存在」会把从未创建的组当成已建，界面就少掉「添加」入口；
    /// 删除（`disabled=1` + `init=0`）之后也会回不到未创建态。默认 `true` 兼容没有 `init` 的旧固件。
    var initialized = true
    /// 所在 radio 是否被关掉（`wireless.<radio>.disabled=1`）。
    /// 和成员自己的 `disabled` 是两回事：整频段关了，这个频段上所有网络都没有。
    var radioOff = false
    /// 5G 是否允许使用 DFS 信道（`wireless.<radio>.dfs_enable=1`）。
    var dfsEnabled = false
    /// 原始 `htmode`（`EHT40`）。写频宽要保留前面的制式前缀，不能只存数字。
    var htmode = ""
    /// UCI 的发射功率百分比（`txpower=100`）。0 表示这一项没配。
    var txPowerPercent = 0
    /// `channel` 原值：`auto` 或数字。`auto` 时上面那个 `channel` 是实测值。
    var channelMode = ""

    /// 能不能在这一页改：段名都拿不到就不放编辑入口，免得点进去写错段。
    var editable: Bool { !section.isEmpty && !radio.isEmpty }

    var id: String { ifname.isEmpty ? band : ifname }

    /// 官方对 `s1g` 的叫法就是 **Sub-1 GHz**（见 `gl-sdk4-ui-wireless` 里那张频段名表：
    /// `{"2g":"2.4 GHz", …, s1g:"Sub-1 GHz", mld:"MLO"}`）。固件 4.11.0 起这台机器
    /// 可能挂一支 HaLow 外挂（`wireless.halow0`，`band='s1g'`），照旧拼成「S1G GHz」就成了乱码。
    var bandName: String {
        if band.isEmpty { return "无线" }
        if band == "S1G" { return "Sub-1 GHz" }
        return "\(band) GHz"
    }

    var channelLabel: String {
        var parts: [String] = []
        if channel > 0 { parts.append("CH \(channel)") }
        if !width.isEmpty { parts.append("\(width) MHz") }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    /// 信道这一项在界面上的说法：自动时要带出实际落点，否则「自动」等于没说。
    var channelSettingLabel: String {
        if channelMode == "auto" || channelMode.isEmpty {
            return channel > 0 ? "自动 · CH \(channel)" : "自动"
        }
        return "CH \(channelMode)"
    }

    var powerLabel: String {
        txPowerPercent > 0 ? "\(txPowerPercent)%" : (txPower > 0 ? "\(txPower) dBm" : "—")
    }

    /// 这一频段能选的频宽。MT7993 的 2.4G 最高 EHT40、5G 最高 EHT160（固件
    /// `wifi-features-MT7993_1_1/_1_2` 里写死的），列超过上限的选项只会让路由器拒收。
    var widthOptions: [String] {
        // Sub-1 GHz 的带宽写在 `s1g_chanbw`（1/2/4/8 MHz），和 2.4/5/6 的 `htmode`
        // 不是一套东西，所以这里不给选项——那个频段的带宽不在这一页改。
        if band == "S1G" { return [] }
        return band == "2.4" ? ["20", "40"] : ["20", "40", "80", "160"]
    }

    /// 可选信道。5G 只列非 DFS 的那几段——DFS 信道要等 60 秒雷达检测，
    /// 官方 App 也得单独给个「允许 DFS」的开关，这里不摊开。
    var channelOptions: [Int] {
        if band == "2.4" { return Array(1...13) }
        if band == "5" { return [36, 40, 44, 48, 149, 153, 157, 161, 165] }
        return []
    }

    var securityLabel: String {
        switch encryption {
        case "", "none": return "无密码"
        case "psk2", "psk2+ccmp", "psk2+tkip+ccmp": return "WPA2"
        case "psk", "psk+ccmp": return "WPA"
        case "sae", "sae+ccmp", "psk3": return "WPA3"
        case "sae-mixed": return "WPA3 混合"
        case "psk-mixed", "psk-mixed+ccmp": return "WPA/WPA2 混合"
        default: return encryption.uppercased()
        }
    }
}

/// Wi-Fi 安全性（官方无线设置里那一档下拉，写 UCI 的 `encryption`）。
///
/// 只列这台固件真正用得上的四挡：`psk2` / `sae-mixed` / `sae` / `none`。
/// 认不出来的老值（`psk2+tkip+ccmp`、`psk-mixed`）在编辑页里按「不改」处理——
/// 没选中任何一档时保存不会动 `encryption`，免得把固件原有的组合压成别的。
enum WifiSecurity: String, CaseIterable, Identifiable {
    case wpa2 = "psk2"
    case mixed = "sae-mixed"
    case wpa3 = "sae"
    case open = "none"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wpa2: return "WPA2"
        case .mixed: return "WPA2/WPA3 混合"
        case .wpa3: return "WPA3"
        case .open: return "无密码"
        }
    }

    /// 有没有密码这一项。`open` 不用填密码。
    var needsKey: Bool { self != .open }

    /// 从 UCI 的 `encryption` 反查。认不得返回 nil（调用方就不显示选中态）。
    static func match(_ raw: String) -> WifiSecurity? {
        switch raw {
        case "psk2", "psk2+ccmp", "psk2+tkip+ccmp": return .wpa2
        case "sae-mixed": return .mixed
        case "sae", "sae+ccmp", "psk3": return .wpa3
        case "", "none": return .open
        default: return nil
        }
    }
}

/// 一组无线网络：主网络 / 访客 / IoT / 多链路（MLO）。
///
/// 这台机器（GL-MT3600BE，MT7993）每个频段是一条独立的 `wifi-iface`，同一组的两条
/// 只能靠配置里的线索认：访客 / IoT 看 `network=guest|iot`，MLO 看 `wireless.mld0.iface`
/// 里列的那几个网口名，剩下的 `network=lan` 的 AP 就是主网络。
///
/// 三个开关的语义要分清（v3.0.0）：
///   - 成员 `disabled`：这一条 BSS 有没有在广播；
///   - 独立 network 段 `network.guest.disabled`：那个网桥和网段在不在；
///   - 两者都开，用户才认为「这个网络开着」。
struct WifiNetGroup: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case mlo
        case main
        case guest
        case iot

        var title: String {
            switch self {
            case .mlo: return "多链路"
            case .main: return "主网络"
            case .guest: return "访客网络"
            case .iot: return "IoT 网络"
            }
        }

        /// 独立网络段的 UCI 名；主网络与 MLO 没有单独的段。
        var networkName: String {
            switch self {
            case .guest: return "guest"
            case .iot: return "iot"
            default: return ""
            }
        }

        /// 关掉之后要跟着 `ifdown` 的接口名（和 UCI 段同名）。
        var interfaceName: String { networkName }
    }

    var kind: Kind = .main
    var ssid = ""
    var key = ""
    var hidden = false
    /// 组里各频段那条 `wifi-iface`（2.4G / 5G 各一条）。
    var members: [WifiBandInfo] = []
    /// 接在这个组上的在线设备数（按成员网口的关联表相加）。
    var clients = 0
    /// 有没有任何一条成员在广播。
    var broadcasting = false
    /// 独立 network 段（`guest` / `iot`）是否启用；主网络与 MLO 恒为 true。
    var networkOn = true
    /// 段名齐了才能改。
    var editable = true

    var id: String { kind.rawValue }

    var isOn: Bool { broadcasting && networkOn }

    /// 这组网络是否已经「创建」过（决定页面显示控制行还是「＋ 添加」）。
    ///
    /// 和官方同一个口径：主网络看有没有成员；附加网络看 `isOn`、`network` 段是否启用、
    /// 或有没有任何成员被标记为已初始化。删除不是 `uci delete`（模板段要留着），
    /// 所以不能只看 `members.isEmpty`——那样删完还是「已建」。
    var isCreated: Bool {
        guard !members.isEmpty else { return false }
        if kind == .main { return true }
        if isOn || members.contains(where: { $0.initialized }) { return true }
        // 多链路没有独立的 network 段，`networkOn` 恒为 true——不能拿它兜底，
        // 否则删掉之后永远回不到「＋ 添加」（v3.4.8 修）。
        return kind == .mlo ? false : networkOn
    }

    /// 「2.4 GHz + 5 GHz」这种频段串。
    var bandSummary: String {
        let names = members.map(\.bandName).filter { !$0.isEmpty }
        return names.isEmpty ? "未配置" : names.joined(separator: " + ")
    }

    /// 网络页瓦片上那一行小字：**只列开着的频段**，用短名（`2.4G` / `5G` / `6G`）。
    ///
    /// 主网络的瓦片是一行一个频段、带频段名，本来就看得出；访客 / IoT / 多链路
    /// 以前只写 SSID，两三个频段共用同一个名字，用户看不出它到底占了哪几段
    /// （2026-11-18「其他网络在无线模块看不出来开了什么频段的 wifi」）。
    /// `bandSummary` 用全名带单位，半宽瓦片放不下，这里另给一套短名。
    var onBandShort: String {
        let names = members.filter { $0.ssidOn }.map { member -> String in
            switch member.band {
            case "": return ""
            case "2.4": return "2.4G"
            case "S1G": return "Sub-1G"
            default: return member.band + "G"
            }
        }.filter { !$0.isEmpty }
        return names.joined(separator: " · ")
    }

    /// 有没有任意一条成员是加密的（决定编辑页要不要密码行）。
    var needsKey: Bool {
        members.contains { !$0.encryption.isEmpty && $0.encryption != "none" }
    }

    /// 加密方式取第一条成员的（同组几条本来就一致）。
    var securityLabel: String { members.first?.securityLabel ?? "" }

    /// 编辑页要用的加密档位；认不出来时是 nil（保存时不动 `encryption`）。
    var security: WifiSecurity? { members.first.flatMap { WifiSecurity.match($0.encryption) } }

    /// 同组是否用随机 BSSID（按第一条算）。
    var randomBSSID: Bool { members.first?.randomBSSID ?? true }

    /// 现在哪几个频段在广播（编辑页频段开关的初值，值是 `2.4` / `5`）。
    var onBands: Set<String> { Set(members.filter { $0.ssidOn }.map(\.band)) }
}

/// 一个物理网口。
struct NetPortInfo: Identifiable, Equatable {
    var name = ""
    /// `WAN` / `LAN`，按 `ubus` 报的 `l3_device` 判定，判不出时一律 LAN。
    var role = "LAN"
    var up = false
    /// 握手速率（Mbps），断开或读不到时为 0。
    var speed = 0
    /// `full` / `half` / ``（断开时读不到）。
    var duplex = ""

    var id: String { name }

    var speedLabel: String {
        guard speed > 0 else { return up ? "—" : "未连接" }
        if speed >= 1000 { return String(format: "%.0f Gbps", Double(speed) / 1000) }
        return "\(speed) Mbps"
    }

    /// 官方 App 的端口行是「已连接 · 1000 Mbps 全双工」。
    var detailLabel: String {
        guard up else { return "未连接" }
        let bits = speed > 0 ? "\(speed) Mbps" : ""
        let full = duplex == "full" ? "全双工" : ""
        let joined = [bits, full].filter { !$0.isEmpty }.joined(separator: " ")
        return joined.isEmpty ? "已连接" : joined
    }
}

/// OpenClash 的运行状态与面板信息。
///
/// **v3.1.9：加了 `Equatable`，用来挡住「值没变也照写一遍」。**
/// 这份结构每 2 秒被重新拼一次（指标脚本里自带 pidof / 端口 / 密钥），
/// 旧代码无条件 `openClash = info`，等于每拍都通知一遍所有观察者：
/// 代理页整页重算，其中「控制面板」那张卡里的按钮也跟着重建 → 闪。
/// 现在只有真变了才赋值（见 `AppModel.applyClashPresence`）。
struct OpenClashInfo: Equatable {
    var installed = false
    var running = false
    var mode = "rule"
    var config = ""
    var configs: [String] = []
    var panelPort = 9090
    var secret = ""
    var dashboard = ""
    var dashboards: [String] = []
    var panelURL: URL?
}

struct OpenClashMetrics: Equatable {
    var upload: Double = 0
    var download: Double = 0
    var uploadTotal: UInt64 = 0
    var downloadTotal: UInt64 = 0
    var connections: Int = 0
    var memory: UInt64 = 0
    var cpu: Double = 0
    var load: Double = 0
    /// 最近一次是否真的读到了内核接口（curl/wget 失败或密钥不对时为 false）。
    var apiReachable = false
}

/// 一条 OpenClash 订阅（路由器 UCI 里的 `config_subscribe` 段）。
///
/// 订阅不存手机里：路由器上的 UCI 才是唯一来源，网页后台和 App 改的是同一份数据，
/// 所以这里只做「读出来 → 改 → commit」，不在本地另存一份。
/// `name` 同时是产物文件名（`/etc/openclash/config/<name>.yaml`），重名会互相覆盖。
struct ProxySubscription: Identifiable, Hashable {
    /// UCI 段名（`cfg0a1b2c` 或 `@config_subscribe[0]`），增删改都靠它定位。
    var id: String
    var name: String
    /// 原始地址字段，可能有多行：一行一条订阅地址。
    var address: String
    /// 请求时的 User-Agent，OpenClash 默认 `clash-verge/v2.4.5`。
    var ua: String
    var enabled: Bool
    /// 已下载配置文件的修改时间；还没下载过就是 nil。
    var updatedAt: Date?
    /// 节点筛选：命中这些关键词的节点才保留（UCI `keyword`，是个列表）。
    /// 一行一个；一行里用 `&` 连接表示「必须同时包含」，多行之间是「或」，都不区分大小写。
    var keywords: [String] = []
    /// 排除关键词（UCI `ex_keyword`），命中就丢掉，写法同上。
    var excludeKeywords: [String] = []
    /// 排除无效节点快捷项（UCI `de_ex_keyword`：到期 / 流量 / 套餐 / 官网）。
    var defaultExcludeKeywords: [String] = []
    /// 机场报回来的流量和到期（v2.4.19）。列表先渲染基础信息，这一项是后补的，
    /// 所以是可选的：读不到就整块不出现，不留一个「0 B / 0 B」的假条。
    var usage: SubscriptionUsage?

    /// 有没有配过筛选。空 = 不筛，全部节点都留下。
    var hasFilters: Bool { !keywords.isEmpty || !excludeKeywords.isEmpty || !defaultExcludeKeywords.isEmpty }

    /// 判断某个配置文件名（如 `吹雪云.yaml` / `MySub.yml`）是否对应该订阅（忽略大小写与扩展名差异）。
    func matchesConfigFile(_ fileName: String) -> Bool {
        let raw = fileName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !raw.isEmpty else { return false }
        let stem = (fileName as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let subName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !subName.isEmpty else { return false }
        return subName == stem || subName == raw
    }

    var lines: [String] {
        address.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 列表第二行：第一行地址的域名。拿不到 host 就退回原串。
    var host: String {
        guard let first = lines.first else { return "" }
        if let host = URL(string: first)?.host, !host.isEmpty { return host }
        return first
    }

    var detail: String {
        guard !host.isEmpty else { return "没有地址" }
        guard let date = updatedAt else { return host + " · 还没下载" }
        return host + " · " + Self.relative(date)
    }

    private static let relativeDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M 月 d 日更新"
        return formatter
    }()

    static func relative(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "刚刚更新" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前更新" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前更新" }
        if seconds < 86_400 * 7 { return "\(Int(seconds / 86_400)) 天前更新" }
        return relativeDateFormatter.string(from: date)
    }
}

/// 订阅的用量信息，来自机场响应头 `subscription-userinfo`。
///
/// **为什么在 App 里自己请求**：OpenClash 不缓存这个头。它的网页后台每次渲染
/// 配置文件列表都现场 `curl -sLI -X GET` 打一遍订阅地址，从响应头里抠出这一行
/// （`luci-app-openclash/luasrc/controller/openclash.lua` 的 `fetch_sub_info`）。
/// 配置文件和 UCI 里都没有这份数据，想显示就只能照同样的路子重新请求一次。
///
/// 字段语义与 OpenClash 一致：三个数都是**字节**，`expire` 是 Unix 秒，
/// `total = 0` 表示不限量（网页后台显示 ∞），`expire = 0` 表示长期有效。
struct SubscriptionUsage: Hashable {
    var upload: Int64
    var download: Int64
    /// 0 = 不限量。
    var total: Int64
    /// nil = 机场没给这一项；0 = 长期有效。
    var expire: TimeInterval?

    /// 显式写一个初始化器（v2.4.25）。
    ///
    /// 下面那个 `init?(header:)` 把编译器自动生成的 memberwise init 顶掉了，
    /// 而落盘缓存还原时需要「从四个数直接造一个」。没有它就只能拿响应头字符串反序列化，
    /// 那是把「存储格式」和「解析格式」硬绑在一起，改一个准坏另一个。
    init(upload: Int64, download: Int64, total: Int64, expire: TimeInterval?) {
        self.upload = upload
        self.download = download
        self.total = total
        self.expire = expire
    }

    var used: Int64 { upload + download }

    /// 已用比例。总量为 0（不限量）时没有比例可言。
    var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, max(0, Double(used) / Double(total)))
    }

    /// 剩余天数，向上取整；已过期为 0。长期有效或没给到期时间返回 nil。
    func daysLeft(now: Date = Date()) -> Int? {
        guard let expire, expire > 0 else { return nil }
        return max(0, Int(ceil((expire - now.timeIntervalSince1970) / 86_400)))
    }

    var isLifetime: Bool { expire == 0 }

    /// 「已用 / 总量」，总量为 0 时按 OpenClash 的写法显示 ∞。
    var amountText: String {
        let usedText = Self.bytes(used)
        guard total > 0 else { return usedText + " / ∞" }
        return usedText + " / " + Self.bytes(total)
    }

    var percentText: String? {
        guard let fraction else { return nil }
        return String(format: "%.1f%%", fraction * 100)
    }

    /// 剩余流量 = 总量 − 已用（小于 0 按 0，机场偶尔会给出超额的数据）。
    ///
    /// 不限量（`total == 0`）时没有「剩余」可言，返回 nil —— 卡片上就不写这一行，
    /// 而不是画一个 `剩余 ∞` 让人以为还能算出个数。
    var remaining: Int64? {
        guard total > 0 else { return nil }
        return max(0, total - used)
    }

    /// 卡片 / 列表那一行用的「剩余 89.8 GB」。不限量套餐为 nil。
    var remainingText: String? {
        guard let remaining else { return nil }
        return "剩余 " + Self.bytes(remaining)
    }

    /// 卡片上用的短版本：`剩 21 天` / `已过期` / `长期有效`。
    /// 完整版 `expireText` 带日期，订阅列表那一行放得下；配置卡里要跟用量数字并排，
    /// 多十来个字符就会把数字挤成 `…`。
    var shortExpireText: String? {
        guard let expire else { return nil }
        if expire == 0 { return "长期有效" }
        guard let left = daysLeft() else { return nil }
        return left == 0 ? "已过期" : "剩 \(left) 天"
    }

    private static let expireDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yy-MM-dd"
        return formatter
    }()

    /// 到期那一行的文案：`12-01 到期 · 剩 21 天` / `长期有效` / 过期后 `已过期`。
    var expireText: String? {
        guard let expire else { return nil }
        if expire == 0 { return "长期有效" }
        let date = Date(timeIntervalSince1970: expire)
        let day = Self.expireDateFormatter.string(from: date)
        guard let left = daysLeft() else { return day + " 到期" }
        if left == 0 { return day + " · 已过期" }
        return day + " · 剩 \(left) 天"
    }

    /// 和 OpenClash 的 `fs.filesize` 对齐：超过 1 GB 用 GB，其余 MB / KB，只留一位小数。
    static func bytes(_ value: Int64) -> String {
        let v = Double(max(0, value))
        if v >= 1024 * 1024 * 1024 { return String(format: "%.1f GB", v / 1_073_741_824) }
        if v >= 1024 * 1024 { return String(format: "%.1f MB", v / 1_048_576) }
        if v >= 1024 { return String(format: "%.1f KB", v / 1024) }
        return "\(Int(v)) B"
    }

    /// 从 `subscription-userinfo: upload=1; download=2; total=3; expire=4` 里抠数字。
    /// 键名大小写不敏感（各机场写法不统一），缺 `total` 就当不限量。
    init?(header: String) {
        let lower = header.lowercased()
        guard lower.contains("subscription-userinfo") else { return nil }

        func number(_ key: String) -> Int64? {
            guard let range = lower.range(of: key + "=") else { return nil }
            let digits = lower[range.upperBound...].prefix { $0.isNumber }
            return digits.isEmpty ? nil : Int64(digits)
        }

        guard let up = number("upload"), let down = number("download") else { return nil }
        upload = up
        download = down
        total = number("total") ?? 0
        expire = number("expire").map(TimeInterval.init)
    }
}

/// 一次操作的结果，摊在弹窗里给人看。
///
/// 为什么不用系统 `alert`：sheet 里系统弹窗的锚点会算错、有时干脆不显示（v1.28.21 踩过）。
/// 为什么必须有它：`errorMessage` 只在登录页和设置页渲染，弹窗里调 `presentError`
/// 等于把错误丢进黑洞——v2.1.0 用户点「立即更新」毫无反应就是这么来的。
struct Notice: Equatable {
    enum Kind { case ok, fail, info }

    var kind: Kind
    var title: String
    var detail: String = ""

    var symbol: String {
        switch kind {
        case .ok: return "checkmark.circle.fill"
        case .fail: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }
}


struct AccessCheck: Identifiable {
    enum Site: String, CaseIterable, Identifiable {
        case baidu
        case netease
        case github
        case youtube

        var id: String { rawValue }

        var title: String {
            switch self {
            case .baidu: return "百度搜索"
            case .netease: return "网易云音乐"
            case .github: return "GitHub"
            case .youtube: return "YouTube"
            }
        }
    }

    /// 用站点做标识，不用新建 UUID：每次检测都会重建数组，
    /// 用 UUID 会让 SwiftUI 认为所有格子都换了新的，整块重新插入、动画乱闪。
    var id: String { site.id }
    var site: Site
    var success = false
    var latency: Int = 0
    var tested = false
}

struct FlashInfo: Equatable {
    var total: UInt64 = 0
    var systemUsed: UInt64 = 0
    var appUsed: UInt64 = 0
    var available: UInt64 = 0

    var hasData: Bool { total > 0 }

    /// total 只由系统看得见的两块算出来：只读固件（squashfs）+ 可写分区，
    /// 所以永远不会超过物理闪存，「已用 + 剩余 = 共」也恒成立，
    /// 圆环填到哪儿和中间的百分比是同一个数。
    var usedBytes: UInt64 {
        guard total > 0 else { return 0 }
        return min(total, systemUsed &+ appUsed)
    }

    var usedFraction: Double {
        total > 0 ? min(1, Double(usedBytes) / Double(total)) : 0
    }

    /// 系统只读分区及引导占用比例（`systemUsed / total`）。
    var systemFraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(systemUsed) / Double(total))
    }

    /// 用户可写分区（应用 / 插件 / 配置）占用比例（`appUsed / total`）。
    var appFraction: Double {
        guard total > 0 else { return 0 }
        let remainAfterSystem = max(0, 1.0 - systemFraction)
        return min(remainAfterSystem, Double(appUsed) / Double(total))
    }

    /// 剩余可用空间比例（`available / total`）。
    var availableFraction: Double {
        guard total > 0 else { return 0 }
        return max(0, min(1, Double(available) / Double(total)))
    }
}

/// 速度曲线上的一个点。只保留画图要用的两个值，
/// 以前还顺带存了 cpu / memory，但没有任何视图读它——每 2 秒多存两份 Double，
/// 只为了让整个数组多一次拷贝。
/// 速度曲线的一个采样点。
/// 以前是 `Identifiable` + `id = UUID()`，但全仓没有任何 `ForEach` 用它——
/// 每 2 秒白生成一个 UUID，数组还因为 id 不同没法直接比较（v2.1.13 去掉）。
struct HistoryPoint {
    let date: Date
    let download: Double
    let upload: Double
}

// MARK: - 风扇控制

/// 路由器上的风扇控制状态，字段与 `gl-fanctrl` 插件的 UCI 配置一一对应。
///
/// 参考 https://github.com/XIAOZHAOXSXH/gl-fanctrl —— 它把风扇接管逻辑放在一个 procd
/// 守护进程里，配置写在 `/etc/config/gl_fanctrl`，界面只是这个配置的另一个入口。
/// 所以本 App **不自己算曲线、也不直接写 sysfs**：只读写同一份 UCI 配置再重启服务，
/// 免得和守护进程抢同一个 cooling_device（两边各写一次，风扇会来回跳）。
struct FanControlState: Equatable {
    enum Mode: String, CaseIterable, Identifiable {
        case auto
        case manual

        var id: String { rawValue }
        var title: String { self == .auto ? "自动" : "手动" }
    }

    /// 装了这个插件没有（`/etc/config/gl_fanctrl` 是否存在）。
    var installed = false
    /// 有没有成功读过一次。没读过之前不能一口咬定「未安装」——
    /// 刚打开面板那半秒，`installed` 还是默认的 false。
    var loaded = false

    // 官方温控（/etc/config/glfan + /etc/init.d/gl_fan）
    /// 路由器是否具备官方温控配置（`/etc/config/glfan` 是否存在）。
    var officialSupported = false
    /// 官方温控是否启用（`glfan.globals.enabled != "0"`）。
    var officialEnabled = true
    /// 官方温控目标温度阈值（°C，`glfan.globals.temperature`，官方范围 70~90）。
    var officialTemperature = 75
    /// 官方温控最小可调温度（°C，`glfan.globals.minimum_temperature`，默认 70）。
    var officialMinTemperature = 70
    /// 官方温控提示阈值（°C，`glfan.globals.warn_temperature`，低于等于此值时风扇可能持续运行，默认 75）。
    var officialWarnTemperature = 75
    /// 官方 `gl_fan` 服务是否在运行。
    var officialRunning = false

    // 配置（UCI）
    var enabled = false
    var mode: Mode = .auto
    var startTemp = 70
    var wallTemp = 76
    var criticalTemp = 88
    var hysteresis = 3
    var startPercent = 35
    var maxPercent = 100
    var manualPercent = 0
    var pollInterval = 2

    // 运行态（sysfs / proc）
    var temperature: Double?
    var rpm: Double?
    /// cooling_device 的 cur_state 按 max_state 换算出来的百分比。
    var pwmPercent: Int?
    /// gl-fanctrl 守护进程是否在跑。官方 gl_fan 的进程名在各型号固件里不统一，
    /// 探不准就不显示——宁可少一格信息，也不要给一个会骗人的绿点。
    var pluginRunning = false

    // v1.28.28 删掉了 `expectedPercent`：它唯一的用途是风扇页那行
    //「按曲线此刻应为 x%」的提示，而用户要求把那行去掉。
    // 那个数只把温度代进曲线算一遍，界面上既不解释依据、也不带操作，
    // 读的人还得自己判断「29% 和实测 26% 算不算异常」。留着就是死代码。
    // 想恢复的话：`startPercent + (t - startTemp)/(wallTemp - startTemp) * (maxPercent - startPercent)`，
    // 还要处理回差带和温度墙以上两段。
}

// MARK: - 定时任务（固件 gl_timer，v3.6.6 从零重写）
//
// 依据 REA 逆向 `/etc/init.d/gl_timer`、`/usr/bin/gl_timer_control_wifi`、
// `oui-httpd/rpc/timer` 与官方前端 `gl-sdk4-ui-timedtask.common.js`：
// 1. `gl_timer.global.<BAND>_func` 决定该频段走 `turn_onoff` 还是 `power_switch`；
// 2. `turn_onoff` 下同时管理主网络（`<band>wifi`）与访客网络（`<band>guestwifi`，受
//    `glconfig.general.mode == router` 与 `network.lan.ipaddr != network.guest.ipaddr` 约束）；
// 3. `power_switch` 写 `<band>txpowerwifi`（`MLD` 仅支持 `turn_onoff`）；
// 4. `week` 为 0–6（0 = 周日），空格分隔存入 uci，`gl_timer` 转成逗号后交给 crond。

/// 星期集合与时间字符串工具（0 = 周日，1…6 = 周一…周六）。
enum TimerWeek {
    static let everyDay: Set<Int> = Set(0...6)
    static let workdays: Set<Int> = Set(1...5)
    static let weekend: Set<Int> = [0, 6]

    static func hhmm(_ minutes: Int) -> String {
        let clamped = ((minutes % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    /// 写回 uci 的空格分隔值；空集合兜底为每天，避免固件生成残缺 cron 行被静默丢弃。
    static func uciValue(_ week: Set<Int>) -> String {
        let valid = week.filter { (0...6).contains($0) }
        let target = valid.isEmpty ? everyDay : valid
        return target.sorted().map(String.init).joined(separator: " ")
    }

    static func parse(_ raw: String?) -> Set<Int> {
        let tokens = (raw ?? "").split { $0 == " " || $0 == "," }
        let days = Set(tokens.compactMap { Int($0) }.filter { (0...6).contains($0) })
        return days.isEmpty ? everyDay : days
    }

    static func label(_ week: Set<Int>) -> String {
        let days = week.filter { (0...6).contains($0) }
        if days.count == 7 { return "每天" }
        if days == workdays { return "工作日" }
        if days == weekend { return "周末" }
        if days.isEmpty { return "每天" }
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        return days.sorted().map { "周" + names[$0] }.joined(separator: "、")
    }
}

/// Wi-Fi 频段的定时工作模式（对应 `gl_timer.global.<BAND>_func`）。
enum TimerWifiMode: String, CaseIterable, Identifiable, Equatable {
    case turnOnOff = "turn_onoff"
    case powerSwitch = "power_switch"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .turnOnOff: return "开启 / 关闭"
        case .powerSwitch: return "切换发射功率"
        }
    }

    var shortTitle: String {
        switch self {
        case .turnOnOff: return "开/关"
        case .powerSwitch: return "切功率"
        }
    }
}

/// 定时切换发射功率的档位（对应 `gl_timer` 与 `gl_timer_control_wifi` 校验白名单）。
enum TimerTxPower: String, CaseIterable, Identifiable, Equatable {
    case max = "Max"
    case high = "High"
    case medium = "Medium"
    case low = "Low"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .max: return "最大"
        case .high: return "高"
        case .medium: return "中"
        case .low: return "低"
        }
    }

    static func parse(_ raw: String?) -> TimerTxPower {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "high": return .high
        case "medium": return .medium
        case "low": return .low
        default: return .max
        }
    }
}

/// 一组「开始 / 结束」时段配置（主/访客 Wi-Fi 开关、指示灯、屏幕共用）。
struct TimerRange: Equatable {
    var enabled = false
    var startMinutes = 7 * 60
    var endMinutes = 22 * 60
    var week: Set<Int> = TimerWeek.everyDay

    var isOvernight: Bool { endMinutes < startMinutes }
    var isSameTime: Bool { startMinutes == endMinutes }
    var startText: String { TimerWeek.hhmm(startMinutes) }
    var endText: String { TimerWeek.hhmm(endMinutes) }
    var weekText: String { TimerWeek.label(week) }

    func summary(startLabel: String = "开", endLabel: String = "关") -> String {
        let nextPrefix = isOvernight ? "次日 " : ""
        return "\(weekText) \(startText)\(startLabel) · \(nextPrefix)\(endText)\(endLabel)"
    }
}

/// 定时重启配置（对应 `gl_timer.reboot`）。
struct TimerRebootConfig: Equatable {
    var enabled = false
    var minutes = 3 * 60
    var week: Set<Int> = TimerWeek.everyDay

    var timeText: String { TimerWeek.hhmm(minutes) }
    var weekText: String { TimerWeek.label(week) }
    var summary: String { "\(weekText) · \(timeText)" }
}

/// Wi-Fi 定时切换发射功率配置（对应 `gl_timer.<prefix>txpowerwifi`）。
struct TimerPowerConfig: Equatable {
    var enabled = false
    var switchMinutes = 22 * 60
    var restoreMinutes = 7 * 60
    var switchPower: TimerTxPower = .low
    var restorePower: TimerTxPower = .max
    var week: Set<Int> = TimerWeek.everyDay

    var isOvernight: Bool { restoreMinutes < switchMinutes }
    var isSameTime: Bool { switchMinutes == restoreMinutes }
    var switchText: String { TimerWeek.hhmm(switchMinutes) }
    var restoreText: String { TimerWeek.hhmm(restoreMinutes) }
    var weekText: String { TimerWeek.label(week) }

    var summary: String {
        let nextPrefix = isOvernight ? "次日 " : ""
        return "\(switchText)→\(switchPower.title) · \(nextPrefix)\(restoreText)→\(restorePower.title)"
    }
}

/// 按物理频段（或 MLO）聚合的 Wi-Fi 定时配置。
struct TimerWifiBand: Identifiable, Equatable {
    /// 固件标准标识：`6G` / `5G` / `2G` / `MLD`。
    let band: String
    var mode: TimerWifiMode = .turnOnOff
    var main = TimerRange()
    var guest = TimerRange()
    var power = TimerPowerConfig()
    /// `router` 模式下且该频段存在访客 VAP（未受限于未建）时为 `true`。
    var guestAvailable = false

    var id: String { band }

    var supportsPowerSwitch: Bool { band != "MLD" }
    var effectiveMode: TimerWifiMode { supportsPowerSwitch ? mode : .turnOnOff }

    var title: String {
        switch band {
        case "6G": return "6 GHz"
        case "5G": return "5 GHz"
        case "2G": return "2.4 GHz"
        case "MLD": return "多链路 (MLO)"
        default: return band
        }
    }

    var shortTitle: String {
        switch band {
        case "6G": return "6G"
        case "5G": return "5G"
        case "2G": return "2.4G"
        case "MLD": return "MLO"
        default: return band
        }
    }

    private var sectionPrefix: String { band.lowercased() }
    var mainSection: String { "\(sectionPrefix)wifi" }
    var guestSection: String { "\(sectionPrefix)guestwifi" }
    var powerSection: String { "\(sectionPrefix)txpowerwifi" }

    var isAnyEnabled: Bool {
        switch effectiveMode {
        case .turnOnOff:
            return main.enabled || (guestAvailable && guest.enabled)
        case .powerSwitch:
            return power.enabled
        }
    }

    var activeSummary: String {
        switch effectiveMode {
        case .powerSwitch:
            return power.enabled ? power.summary : "未启用 · 切换发射功率"
        case .turnOnOff:
            var parts: [String] = []
            if main.enabled {
                parts.append("主网 \(main.summary())")
            }
            if guestAvailable && guest.enabled {
                parts.append("访客 \(guest.summary())")
            }
            if parts.isEmpty {
                return guestAvailable ? "主网与访客均未启用" : "未启用 · 开启 / 关闭"
            }
            return parts.joined(separator: " · ")
        }
    }
}

/// 定时任务页完整状态（v3.6.6）。
struct ScheduleState: Equatable {
    var loaded = false
    var loadError: String? = nil

    var routerTimeText = ""
    var routerTimeZone = ""
    var cronEnabled = true

    var routerMode = "router"
    var lanGuestConflict = false

    var reboot = TimerRebootConfig()
    var ledAvailable = false
    var led = TimerRange()
    var screenAvailable = false
    var screen = TimerRange()

    var wifiBands: [TimerWifiBand] = []

    var activeCount: Int {
        var count = reboot.enabled ? 1 : 0
        if ledAvailable && led.enabled { count += 1 }
        if screenAvailable && screen.enabled { count += 1 }
        for item in wifiBands {
            switch item.effectiveMode {
            case .turnOnOff:
                if item.main.enabled { count += 1 }
                if item.guestAvailable && item.guest.enabled { count += 1 }
            case .powerSwitch:
                if item.power.enabled { count += 1 }
            }
        }
        return count
    }
}

// MARK: - 页面与采集

/// 轮询跟着页面走：只有当前标签页要用的数据才会被采集。
enum AppPage: String, CaseIterable, Identifiable {
    case overview
    case proxy
    case network
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "概览"
        case .proxy: return "代理"
        case .network: return "网络"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .proxy: return "globe"
        case .network: return "wifi.router"
        case .settings: return "slider.horizontal.3"
        }
    }

    /// TabView 的下标 ↔ 页面。
    ///
    /// v2.6.5 起底栏四项，网络页插在代理与设置之间（用户 2026-11-15 指定位置）。
    /// 改这里的顺序必须同时改 `MainTabs` 里的 `tag`，两处是同一个约定的两半。
    init(tab: Int) {
        switch tab {
        case 1: self = .proxy
        case 2: self = .network
        case 3: self = .settings
        default: self = .overview
        }
    }
}

/// 一项可以单独采集的数据。每一项只属于一个页面，只有那一页在前台时才会去取。
enum PollItem: String, CaseIterable, Identifiable, Codable {
    case core
    case sensors
    case flash
    case devices
    case network
    case clashState
    case clashTraffic
    case clashConnections

    var id: String { rawValue }

    var page: AppPage {
        switch self {
        case .core, .sensors, .flash, .devices: return .overview
        case .network: return .network
        case .clashState, .clashTraffic, .clashConnections: return .proxy
        }
    }

    /// 是否跟着刷新间隔反复采集。
    /// OpenClash 的模式和配置文件列表要问 7 次 uci，只在进入代理页时取一次，
    /// 之后每轮只确认运行状态和面板端口，省下的都是路由器的 CPU。
    var isPeriodic: Bool { self != .clashState }
}

/// 采集计划：哪一页该采哪些项。
///
/// v3.1.7 起设置页里的「采集与刷新」整页删掉了，刷新节奏固定成 2 秒
/// （见 `AppModel.pollSeconds`）。所以这里只剩「哪一页采哪些项」，
/// 不再有秒数、也不再去 UserDefaults 读写（老键在 `AppModel.init` 里顺手清掉）。
struct PollConfiguration {
    func items(on page: AppPage) -> [PollItem] {
        // v2.8.2：概览页的「连接设备」卡改读官方客户端列表（`network`），所以概览也要
        // 采这一项；反过来 `devices`（租约 + ARP 那套旧名单）已经没有界面在用，停采。
        PollItem.allCases.filter { item in
            switch item {
            case .network: return page == .network || page == .overview
            case .devices: return false
            default: return item.page == page
            }
        }
    }
}

// MARK: - DPI 数据统计（v3.9.0）

/// DPI 流量统计时间窗口（与固件 `flow_statistics` RPC 参数一致）。
enum DpiTimeWindow: String, CaseIterable, Identifiable {
    case hour
    case day
    case week

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hour: return "过去 1 小时"
        case .day: return "过去 1 天"
        case .week: return "过去 7 天"
        }
    }

    var shortTitle: String {
        switch self {
        case .hour: return "1 小时"
        case .day: return "1 天"
        case .week: return "7 天"
        }
    }
}

/// DPI 引擎基础状态与版本信息。
struct DpiEngineInfo: Equatable {
    var ready = false
    var programVersion = ""
    var libVersion = ""
}

/// 单个应用或协议在指定时间窗口内的累计流量统计。
struct DpiAppTraffic: Identifiable, Equatable, Hashable {
    var applicationId: String
    var applicationName: String
    var label: String
    var iconURL: String
    var download: Double
    var upload: Double
    var total: Double
    var packets: Int64

    var id: String { "\(applicationId):\(applicationName)" }

    var displayName: String {
        let lowerName = applicationName.lowercased()
        let lowerLabel = label.lowercased()
        if lowerName == "all_traffic" || lowerLabel == "all traffic" {
            return "全部流量"
        }
        if lowerName == "other" || lowerLabel == "other" {
            return "其他流量"
        }
        if !label.isEmpty {
            return label
        }
        return applicationName.isEmpty ? "未知应用" : applicationName
    }
}

/// 分时流量统计桶。
struct DpiTimeBucket: Identifiable, Equatable {
    var startTime: Int
    var endTime: Int
    var download: Double
    var upload: Double
    var total: Double

    var id: Int { startTime }
}

/// 单个终端设备在统计周期内的累计流量明细。
struct DpiClientTraffic: Identifiable, Equatable {
    var mac: String
    var hostname: String
    var download: Double
    var upload: Double
    var total: Double
    var packets: Int64
    var lastActiveTime: Int
    var lastActiveRelative: String

    var id: String { mac.uppercased() }

    /// 将固件返回的英文相对时间（`just now` / `N minutes ago` 等）转为简体中文。
    var localizedLastActive: String {
        let trimmed = lastActiveRelative.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "just now" { return "刚刚" }
        if lower.hasSuffix(" minutes ago") || lower.hasSuffix(" minute ago") {
            let num = trimmed.split(separator: " ").first.map(String.init) ?? ""
            return num.isEmpty ? trimmed : "\(num) 分钟前"
        }
        if lower.hasSuffix(" hours ago") || lower.hasSuffix(" hour ago") {
            let num = trimmed.split(separator: " ").first.map(String.init) ?? ""
            return num.isEmpty ? trimmed : "\(num) 小时前"
        }
        if lower.hasSuffix(" days ago") || lower.hasSuffix(" day ago") {
            let num = trimmed.split(separator: " ").first.map(String.init) ?? ""
            return num.isEmpty ? trimmed : "\(num) 天前"
        }
        return trimmed
    }
}

/// 单个应用的深入流量详情。
struct DpiAppDetail: Equatable {
    var applicationId: String
    var applicationName: String
    var label: String
    var logoURL: String
    var url: String
    var desc: String
    var blocked: Bool
    var totalDownload: Double
    var totalUpload: Double
    var buckets: [DpiTimeBucket]
    var clients: [DpiClientTraffic]
}

/// 数据统计总览聚合状态。
struct DpiOverviewState: Equatable {
    var loaded = false
    var enabled = false
    var engine = DpiEngineInfo()
    var window: DpiTimeWindow = .day
    var totalDownload: Double = 0
    var totalUpload: Double = 0
    var totalBytes: Double = 0
    var apps: [DpiAppTraffic] = []
    var buckets: [DpiTimeBucket] = []
    var clients: [DpiClientTraffic] = []
    var error: String? = nil
}
