import Foundation
import SwiftUI
import Observation

enum AppError: LocalizedError {
    case notConnected
    case cancelled
    case message(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "SSH 尚未连接"
        case .cancelled: return "已取消连接"
        case .message(let value): return value
        }
    }
}

@MainActor
@Observable
final class AppModel {
    var connected = false
    var connecting = false
    var reconnecting = false
    /// 自动重连停止的标志（v3.1.4）。
    ///
    /// `wifi reload` 之后手机要是没回到这台路由器的 Wi-Fi 上（典型场景：把手机正在连的
    /// 那个频段关掉了），以前是「每一拍采集失败 → 立刻重连 → 失败 → 再重连」的无限循环，
    /// 用户看到的就是一直转圈的「正在恢复连接」，而且永远不停。
    /// 现在退避重试约一分钟仍连不上就置这个标志：**停止自动重连**，把重试权交回给用户
    /// （点右上角刷新、或回前台）。用户手动发起时清掉它。
    var autoReconnectPaused = false
    var activityTitle: String?
    var activitySubtitle: String?
    /// 代理操作实时日志进度弹窗（启动 / 关闭 / 重启 / 切换配置与模式 / 更新与添加订阅）。
    var proxyLogSession: ProxyLogSession?
    var busy = false
    /// 访问检查（只读延迟探测）独立于 `busy`，避免检测期间误锁配置列表等其他功能按钮。
    var accessChecking = false
    var status = "未连接"
    var errorMessage: String?
    var stats = OverviewStats()
    var flashInfo = FlashInfo()
    var routerInfo = RouterInfo()
    var devices: [DeviceInfo] = []

    /// 概览页各块「采到过一次」的标记（v3.4.10）。
    ///
    /// 界面靠它区分「还没到」和「到了、值就是 0」：前者画占位条，后者照实显示。
    /// 以前两种情况共用默认值，于是冷启动那 0.3–2 秒先画一版「CPU 0% · 0 台在线 ·
    /// 温度无传感器」，数据一到整页一起跳——用户说的「有些数据会等一会突然闪出来」。
    ///
    /// 只有**真的读到内容**才算有：这一拍命令没跑通（段是空的）时保持 false，
    /// 让占位继续盖着，比先画一版假 0 再纠正要诚实。
    private(set) var statsLoaded = false
    private(set) var sensorsLoaded = false
    private(set) var flashLoaded = false
    /// 静态信息（型号 / 固件 / 主机名 / 核数）问过没有。
    private(set) var infoLoaded = false
    /// 网络页的数据（v2.6.5）。只读，采集项是 `PollItem.network`，
    /// 切到别的页就停——它跟 `stats` 一样是「这一页要看的东西」。
    var network = NetworkInfo()
    /// 跨页跳转请求（v2.8.2）：概览页「连接设备」卡点一下要切到网络页看完整列表。
    /// 值就是标签序号（概览 0 / 代理 1 / 网络 2 / 设置 3），`MainTabs` 处理完立刻置空。
    var tabRequest: Int?
    /// 跨页**定位**（v3.3.3）：光切到网络页还不够，得滚到「设备」那张卡。
    /// 取值 `"clients"` = 设备卡顶部（「查看全部」/ 顶部那行数字）；
    /// `"client:<mac>"` = 那一台设备居中（概览里点某一行）。网络页滚完立刻置空，
    /// 所以它只表示「这一次跳转要落在哪」，不是常驻状态。
    var networkFocus: String?
    /// 每台路由器上一次握手读到的设备名（`/proc/sys/kernel/hostname`），键是连接 id。
    ///
    /// 连接名称留空时拿它当显示名：`Redmi-AX6000` 比 `192.168.8.1` 好认。
    /// 存盘是为了冷启动那一两秒也先显示名字——实时值要到第一轮 `refreshInfo`
    /// 回来才有，不存的话卡片会先闪一下 IP 再变成设备名。
    private var profileHostnames: [String: String] = [:]
    /// 自定义设备名：键是 MAC（租约重新下发时 IP 会变，MAC 不会），没 MAC 才退回 IP。
    var deviceAliases: [String: String] = [:]
    /// 删掉（隐藏）的离线设备。键同上，值是删掉那一刻。
    ///
    /// 路由器上的租约**不动**——那是 dnsmasq 管的文件，手机端去改容易把
    /// 「谁在用这个 IP」搞乱。这里只是本机记账，目标是把「人已经走了、
    /// 只剩一条租约」的僵尸条目从列表里清掉。设备真的回来时自动撤销隐藏，
    /// 所以不需要额外的「恢复」按钮去救它。
    private(set) var hiddenDeviceCount = 0
    /// 自动清理离线设备。
    var autoRemoveOffline: Bool = false {
        didSet {
            guard autoRemoveOffline != oldValue else { return }
            UserDefaults.standard.set(autoRemoveOffline, forKey: Self.autoRemoveKey)
        }
    }
    /// 离线多久算「可以清掉」，默认 1 小时。
    var offlineRemoveMinutes: Int = 60 {
        didSet {
            guard offlineRemoveMinutes != oldValue else { return }
            UserDefaults.standard.set(offlineRemoveMinutes, forKey: Self.offlineMinutesKey)
        }
    }

    private static let hiddenDevicesKey = "hiddenDeviceKeys"
    private static let offlineSinceKey = "offlineSinceKeys"
    private static let autoRemoveKey = "autoRemoveOffline"
    private static let offlineMinutesKey = "offlineRemoveMinutes"

    /// 被删掉的设备：MAC → 删除时间。
    @ObservationIgnored private var hiddenDeviceKeys: [String: Date] = [:]
    /// 每台设备「第一次被发现离线」的时刻，用来算自动清理的时长。
    @ObservationIgnored private var offlineSince: [String: Date] = [:]
    /// 采集到的全部设备（含被删掉的）。筛选后的才是 `devices`。
    @ObservationIgnored private var allDevices: [DeviceInfo] = []

    /// 风扇控制（gl-fanctrl 插件）。只在打开控制面板时才去问，不跟着轮询跑：
    /// 一份配置要塞十来次 uci，每 2 秒问一次纯属浪费路由器的 CPU。
    var fan = FanControlState()
    /// 正在写风扇配置（面板里按钮转圈、同时避免连点）。
    var fanBusy = false

    /// 定时任务（固件 `gl_timer`）。和风扇一样只在页面打开时读写，不进轮询。
    var schedule = ScheduleState()
    /// 正在写定时任务（保存按钮转圈、同时避免连点）。
    var scheduleBusy = false
    /// 指示灯状态（进设置页、切到设置页、回前台、关掉网页后台时按需读取，不进高频轮询）。
    var ledLoaded = false
    /// 当前固件是否支持 `/etc/init.d/gl_led` 指示灯控制。
    var ledSupported = false
    /// 路由器指示灯当前开关状态。
    ///
    /// 默认 **false**（v3.8.14）：旧值是 true，设置页在「已连接但还没回读」时就把开关画成开，
    /// 读回来是关的再跳一次——看着像「每次打开软件，指示灯自己从开变成关」。
    /// 现在未回读时改画骨架行，这个默认值只在读取失败时才会露出来。
    var ledEnabled = false
    /// 正在读写指示灯状态（避免连点）。
    var ledBusy = false
    /// 正在发送重启路由器指令。
    var rebootingRouter = false
    /// 当前固件是否支持 GL.iNet DPI 数据统计（`/usr/lib/oui-httpd/rpc/flow_statistics`）。
    var dpiSupported = false
    /// DPI 数据统计当前配置开关状态（供设置页条目与快捷入口读取）。
    var dpiEnabled = false
    /// DPI 数据统计页聚合状态（只在页面打开或操作时按需拉取，不进 2 秒轮询）。
    var dpiState = DpiOverviewState()
    /// 正在加载 DPI 数据统计总览。
    var dpiLoading = false
    /// 正在切换 DPI 数据统计开关或清空数据（避免连点）。
    var dpiBusy = false
    /// DPI 总览请求递增序号，快速切换时间窗时丢弃过期响应。
    @ObservationIgnored private var dpiRequestToken = 0

    var openClash = OpenClashInfo()
    /// OpenClash 的完整状态（装没装、代理模式、配置列表）是否已经成功问过一次。
    ///
    /// 「还没问」和「问过、确定没装」是两件事。以前两种情况都用默认值 false 表示，
    /// 于是刚进网络代理页的那几秒，界面会一口咬定「未检测到插件」，
    /// 顶部那两排按钮也跟着被整段拿掉——用户看到的就是「空白很久，按钮才蹦出来」。
    private(set) var ocStateLoaded = false
    /// 状态探针正在跑（进代理页时先单独问一次，不等那条要 curl 内核的指标命令）。
    private(set) var ocStateLoading = false
    var ocMetrics = OpenClashMetrics()
    /// 指标脚本有没有成功跑过一轮。
    ///
    /// `ocMetrics.apiReachable` 的默认值是 false，光看它分不清「面板真的不通」和
    /// 「第一拍还没回来」。控制面板徽标要靠这个区分，否则进页面会先闪一下「未运行」再变绿。
    private(set) var ocMetricsLoaded = false
    /// 「面板这条路通不通」的单值快照：只在**翻转**的时候才赋值。
    ///
    /// **v3.1.9**：以前界面直接读 `ocMetrics.apiReachable`，而这个结构里还装着
    /// 秒变的流量数字——于是「控制面板」那张卡每 2 秒都被判定为「依赖变了、要重算」，
    /// 卡里那颗按钮跟着闪。拆出这个只装 bool 的字段后，同样的结论取一次、只在
    /// true/false 真的换边时通知界面，卡就和 2 秒那条节奏脱钩了。
    private(set) var ocPanelReachable = false
    /// 路由器上的订阅列表（UCI `config_subscribe`）。只在打开配置弹窗时读一次，
    /// 不跟着轮询：订阅是低频数据，改一次才动一次。
    var subscriptions: [ProxySubscription] = []
    /// 正在更新的订阅名；nil = 空闲。
    private(set) var subsBusy: String?
    /// 用户刚在本地改过、路由器还没确认的开关状态（键 = UCI 段名）。
    ///
    /// 读列表是异步的：点开关的同时如果正好有一次 `loadSubscriptions` 在飞，
    /// 它带回来的是**改之前**的值，回来就把刚关掉的开关又打开——真机上表现为
    /// 「第一次进这页，开关关了它自己又打开」。这里把未确认的改动压住，
    /// 直到某次读列表真的读回同一个值才放手。
    @ObservationIgnored private var pendingEnabled: [String: Bool] = [:]
    private(set) var subsLoaded = false
    /// 正在读当前配置那一条订阅的流量。界面用它显示「正在读取流量…」。
    ///
    /// 用量本身不放单独的表，直接回填进 `subscriptions[i].usage`：列表、编辑页
    /// 拿的是同一份值，不会出现「列表里有流量、点进编辑就没了」。
    private(set) var subUsageLoading = false
    /// 「刷新流程」正在跑——从点下按钮到 curl 回来**整段**都算（v2.4.23）。
    ///
    /// 和 `subUsageLoading` 的区别就是那个时间差：`subUsageLoading` 要等前面的
    /// 探针 / 读订阅列表跑完才置位，中间这段时间按钮毫无变化，用户以为没点到，
    /// 于是连点——而 SSH 是串行队列，点三次就是排三次，一次比一次慢。
    /// 现在按钮一按就置位，界面上立刻转圈；同一时间只允许一条刷新在飞。
    private(set) var subUsageRefreshing = false
    /// 上一次读取失败的原因（成功时清空）。v2.4.21 起界面上要显示出来：
    /// 上一版读不到就静默留白，谁也不知道是机场没给还是命令没跑起来。
    private(set) var subUsageError: String?
    /// 上一次读成功的时间点，卡片上显示「几分钟前」。
    private(set) var subUsageAt: Date?
    /// 上一次读成功的时间：来回切页面时 30 秒内不重复打机场接口。
    @ObservationIgnored private var subUsageFetchedAt: Date?
    /// 上一次**真正发出请求**的时间，成败都记（v2.4.22）。
    ///
    /// 自动加载的节流靠它：失败时 `subUsageFetchedAt` 不会更新，只看那一个的话，
    /// 每切一次页就会重打一次机场接口，机场那边看着像在刷订阅。
    @ObservationIgnored private var subUsageAttemptAt: Date?
    /// 用量缓存（键是订阅名）。
    ///
    /// 必须留着：`loadSubscriptions` 每次都会拿 UCI 重造一遍数组，`usage` 随之清零。
    /// 没有这份缓存，30 秒内第二次进这一页就会看到「流量没了」——数据其实还在，
    /// 只是被列表刷新冲掉了。
    @ObservationIgnored private var subUsageCache: [String: SubscriptionUsage] = [:]
    /// 落盘的流量快照（v2.4.25），键是**配置文件名全名**（`Aurora.yaml`，小写去空白）。
    ///
    /// 为什么不用订阅名做键：冷启动第一帧订阅列表还没读回来（`loadSubscriptions`
    /// 要等 SSH），`currentConfigSubscription` 是 nil，按名字什么都查不到；
    /// 而配置文件全名——`oc.config` 一去扩展名就能比，`oc.config` 本身没探测到时
    /// 退回上次读成功时记下的那个——**第一帧就拿得到**。所以这份缓存只能按文件名存。
    private var usageSnapshots: [String: StoredUsage] = AppModel.loadUsageSnapshots()
    /// 上一次读成功时用的配置文件名全名（落盘）。冷启动 `oc.config` 还没回来的那几秒靠它。
    ///
    /// 界面也会拿它当标题（`configTitle`）：那几秒卡片下面已经画出缓存流量了，
    /// 标题还写「读取中…」会显得自相矛盾。
    private(set) var lastConfigFileName: String? = AppModel.loadLastConfigName()
    /// 「2 秒后再去拉」的定时任务。重复调度直接取消重排，
    /// 所以页面挂载、连接完成两声铃不会变成两次请求。
    @ObservationIgnored private var usageAutoTask: Task<Void, Never>?
    /// 弹窗里的操作结果（成功/失败/进行中的说明）。见 `Notice` 的注释：
    /// 弹窗里没有系统 alert 可用，`errorMessage` 又只在登录页/设置页渲染，
    /// 所以订阅相关的每一步都必须往这里写一条，否则界面看起来「什么都没发生」。
    var notice: Notice?
    var accessChecks = AccessCheck.Site.allCases.map { AccessCheck(site: $0) }
    var history: [HistoryPoint] = []
    var profiles: [RouterProfile] = []
    var currentProfileID: UUID?
    var moduleOrder: [OverviewModule] = OverviewModule.allCases
    var hiddenModules: Set<OverviewModule> = []
    /// 采集节奏：固定 2 秒（v3.1.7）。
    ///
    /// 以前这里是 `pollConfig`，能在设置页里 1～15 秒之间调、存进 UserDefaults。
    /// 那个二级页整页删掉之后就没有入口了，再留着一个可变值只会变成「看得见
    /// 却改不了」的隐藏状态（老用户存过 5 秒就永远是 5 秒），索性固定下来；
    /// 老键在 `init` 里清掉。
    let pollSeconds: Double = 2

    /// 当前在看的标签页。采集只跟着它走：切到设置页就完全停下。
    private(set) var activePage: AppPage = .overview

    @ObservationIgnored private var ssh = SSHService()
    /// 正在尝试建立的新会话：成功之后才顶替掉 `ssh`，
    /// 失败或用户中途停止时旧会话还活着，界面可以直接退回上一台路由器。
    @ObservationIgnored private var attemptService: SSHService?
    /// 这次尝试开始时连着谁，用来失败/取消后回滚。
    @ObservationIgnored private var attemptFallback: (profileID: UUID?, password: String?, connected: Bool)?
    /// 当前 SSH 会话实际连的是哪个连接（不是「选中」的那个），
    /// 回滚时以它为准，避免把刚点到一半的新连接当成上一台。
    private var sessionProfileID: UUID?
    /// 尝试序号：取消后旧任务收尾时据此判断自己是否已经过期。
    @ObservationIgnored private var attemptToken = 0
    /// 上一次连接尝试是否失败（不是取消），弹窗据此决定显示失败还是成功。
    private(set) var lastConnectFailed = false
    /// 这次尝试的目标。失败回滚后 `currentProfile` 已经变回上一台了，
    /// 弹窗的标题和「重试」得靠它，不能用 currentProfile。
    private(set) var attemptTarget: (profile: RouterProfile, password: String)?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// 错误提示的自动消失计时器。
    @ObservationIgnored private var errorExpiry: Task<Void, Never>?
    /// 网络代理页「拿到状态后跑一次访问检测」的开关，进页面置真、跑完置假。
    @ObservationIgnored private var pendingAccessCheck = false
    /// 最近一次访问检测的时间，界面上用来显示「最近检测 xx:xx」。
    private(set) var lastAccessCheckAt: Date?
    @ObservationIgnored private var activePassword: String?
    @ObservationIgnored private var lastSuccessfulPoll: Date?
    @ObservationIgnored private var lastReconnectAttempt: Date?
    /// 退到后台的时刻（v3.3.8）。回前台时用它判断「旧会话还值不值得探」：
    /// 三分钟内探一下（连接多半还活着，直接复用），超过就直接完整重连。
    @ObservationIgnored private var backgroundedAt: Date?
    /// 停留在不需要 2 秒轮询的二级页期间挂起父页轮询的引用计数。
    @ObservationIgnored private var secondarySuspendCount = 0
    /// CPU / 网速都是「两次读数做差再除以时间」算出来的，所以必须记住上一拍的时间。
    /// 缺了这个时间戳，两轮挨得太近时除的是一个几十毫秒的窗口，占用率会蹦到 100%。
    @ObservationIgnored private var lastCpuTotal: Double?
    @ObservationIgnored private var lastCpuIdle: Double?
    @ObservationIgnored private var lastCpuDate: Date?
    @ObservationIgnored private var lastRx: Double?
    @ObservationIgnored private var lastTx: Double?
    @ObservationIgnored private var lastNetDate: Date?
    /// 上一轮采集的开始时间：切页时用它挡掉「紧接着又来一轮」的重复采集。
    @ObservationIgnored private var lastTickAt: Date?
    @ObservationIgnored private var lastOcPid = ""
    @ObservationIgnored private var lastOcTicks: Double?
    @ObservationIgnored private var lastOcTotal: Double?
    /// /traffic 取不到时的兜底基线：用 /connections 的累计值做差算速度。
    @ObservationIgnored private var lastOcUploadTotal: UInt64?
    @ObservationIgnored private var lastOcDownloadTotal: UInt64?
    @ObservationIgnored private var lastOcTotalDate: Date?

    init() {
        // 这两个有 didSet，必须在 init 里显式赋值（在 init 里赋值不会触发 didSet）。
        autoRemoveOffline = UserDefaults.standard.bool(forKey: Self.autoRemoveKey)
        let storedMinutes = UserDefaults.standard.integer(forKey: Self.offlineMinutesKey)
        offlineRemoveMinutes = storedMinutes > 0 ? storedMinutes : 60
        // v3.1.7：刷新间隔改成固定 2 秒，「采集与刷新」页已删。老版本存下的
        // 秒数（可能是 1～15 任意值）再留着就成了没人能改的隐藏状态，顺手清掉。
        UserDefaults.standard.removeObject(forKey: "pollConfiguration")
        loadProfiles()
        loadModules()
        loadDeviceAliases()
        loadHiddenDevices()
        loadProfileHostnames()
    }

    // MARK: - 连接显示名

    private static let profileHostnamesKey = "profileHostnames"

    private func loadProfileHostnames() {
        guard let stored = UserDefaults.standard.dictionary(forKey: Self.profileHostnamesKey) else {
            return
        }
        for (key, value) in stored {
            if let name = value as? String, !name.isEmpty {
                profileHostnames[key] = name
            }
        }
    }

    /// 卡片/列表上那条连接叫什么。
    ///
    /// 三级回退：用户自己填的名称 → 路由器的设备名 → IP。
    /// 设备名优先取当前会话的实时值（换了路由器立刻跟着变），
    /// 没连上或还没来得及采集时用上一次存下的，最后才退回地址。
    func connectionName(for profile: RouterProfile) -> String {
        if !profile.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return profile.label
        }
        if profile.id == sessionProfileID {
            let live = routerInfo.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            if !live.isEmpty { return live }
        }
        if let cached = profileHostnames[profile.id.uuidString], !cached.isEmpty {
            return cached
        }
        return profile.host
    }

    /// 采到设备名就记一笔，顺带写盘。
    ///
    /// 只在**会话身份**上记账：`refreshInfo` 回来的值一定属于当前连上的那台，
    /// 而切换过程中 `currentProfileID` 可能已经先指向新的了。
    private func rememberHostname(_ hostname: String) {
        let name = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let id = sessionProfileID else { return }
        let key = id.uuidString
        guard profileHostnames[key] != name else { return }
        profileHostnames[key] = name
        UserDefaults.standard.set(profileHostnames, forKey: Self.profileHostnamesKey)
    }

    // MARK: - 设备别名

    private func aliasKey(_ device: DeviceInfo) -> String {
        let mac = device.mac.trimmingCharacters(in: .whitespaces).uppercased()
        return mac.isEmpty ? device.ip : mac
    }

    /// 列表里显示的名字：改过就用自定义的，没改过就是租约里的主机名。
    func displayName(for device: DeviceInfo) -> String {
        let custom = deviceAliases[aliasKey(device)]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? device.name : custom
    }

    func hasAlias(_ device: DeviceInfo) -> Bool {
        !(deviceAliases[aliasKey(device)] ?? "").isEmpty
    }

    /// 传空串（或与原名相同）就是恢复 DHCP 里的名字。
    func setDeviceAlias(_ name: String, for device: DeviceInfo) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = aliasKey(device)
        if trimmed.isEmpty || trimmed == device.name {
            deviceAliases.removeValue(forKey: key)
        } else {
            deviceAliases[key] = trimmed
        }
        UserDefaults.standard.set(deviceAliases, forKey: "deviceAliases")
    }

    private func loadDeviceAliases() {
        if let stored = UserDefaults.standard.dictionary(forKey: "deviceAliases") {
            deviceAliases = stored.compactMapValues { $0 as? String }
        }
    }

    // MARK: - 删掉离线设备

    /// 当前列表里还能删的（离线的）设备有几台。
    var offlineDeviceCount: Int {
        devices.filter { !$0.online }.count
    }

    /// 删掉指定的设备。**只对离线的生效**——在线的点删除会被忽略，
    /// 免得手滑把正在用的设备从列表里抹掉（它其实也没法「删」，
    /// 租约还在、设备还在连，下一轮采集就会回来）。
    func removeDevices(_ targets: [DeviceInfo]) {
        let now = Date()
        var removed = false
        for device in targets where !device.online {
            let key = aliasKey(device)
            hiddenDeviceKeys[key] = now
            offlineSince.removeValue(forKey: key)
            removed = true
        }
        guard removed else { return }
        saveHiddenDevices()
        applyDeviceVisibility()
    }

    /// 把删掉的设备全放回来。设备下次上线其实也会自动回来，
    /// 这个入口是给「手滑删错」留的后路。
    func restoreHiddenDevices() {
        guard !hiddenDeviceKeys.isEmpty else { return }
        hiddenDeviceKeys.removeAll()
        offlineSince.removeAll()
        saveHiddenDevices()
        applyDeviceVisibility()
    }

    /// 采集结果 → 可见列表。被删掉的、还没上线的都不进来。
    private func applyDeviceVisibility() {
        let nextDevices = allDevices.filter { hiddenDeviceKeys[aliasKey($0)] == nil }
        if nextDevices != devices { devices = nextDevices }
    }

    private func loadHiddenDevices() {
        hiddenDeviceKeys = Self.loadDateMap(Self.hiddenDevicesKey)
        offlineSince = Self.loadDateMap(Self.offlineSinceKey)
        hiddenDeviceCount = hiddenDeviceKeys.count
    }

    private func saveHiddenDevices() {
        UserDefaults.standard.set(hiddenDeviceKeys.mapValues { $0.timeIntervalSince1970 },
                                  forKey: Self.hiddenDevicesKey)
        UserDefaults.standard.set(offlineSince.mapValues { $0.timeIntervalSince1970 },
                                  forKey: Self.offlineSinceKey)
        hiddenDeviceCount = hiddenDeviceKeys.count
    }

    private static func loadDateMap(_ key: String) -> [String: Date] {
        guard let stored = UserDefaults.standard.dictionary(forKey: key) else { return [:] }
        var result: [String: Date] = [:]
        for (name, value) in stored {
            if let seconds = value as? Double {
                result[name] = Date(timeIntervalSince1970: seconds)
            }
        }
        return result
    }

    var currentProfile: RouterProfile? {
        profiles.first { $0.id == currentProfileID }
    }

    var visibleModules: [OverviewModule] {
        moduleOrder.filter { !hiddenModules.contains($0) }
    }

    func isVisible(_ module: OverviewModule) -> Bool {
        !hiddenModules.contains(module)
    }

    func setModule(_ module: OverviewModule, visible: Bool) {
        if visible { hiddenModules.remove(module) } else { hiddenModules.insert(module) }
        saveModules()
    }

    func moveModules(from source: IndexSet, to destination: Int) {
        moduleOrder.move(fromOffsets: source, toOffset: destination)
        saveModules()
    }

    func resetModules() {
        moduleOrder = OverviewModule.allCases
        hiddenModules = []
        saveModules()
    }

    // MARK: - Connections

    /// 连接并保存一台路由器。
    ///
    /// 两个网页后台端口分开传（v3.6.3）：`webPort` 是 LuCI、`officialPort` 是官方后台。
    /// 都给了默认值，老调用点（只往下传一个端口）不会因为少一个参数就编译不过。
    func connect(host: String, port: Int, user: String, password: String,
                 label: String = "", webPort: Int? = 8080,
                 officialPort: Int? = 80) async {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !password.isEmpty else {
            presentError("请填写路由器地址和密码")
            return
        }

        var profile: RouterProfile
        if let index = profiles.firstIndex(where: {
            $0.host == cleanHost && $0.port == port && $0.user == user
        }) {
            profile = profiles[index]
            if !label.isEmpty { profile.label = label }
            profile.webPort = webPort
            profile.officialPort = officialPort
            profile.portsExplicit = true
            profiles[index] = profile
        } else {
            profile = RouterProfile(label: label, host: cleanHost, port: port,
                                    user: user, webPort: webPort,
                                    officialPort: officialPort,
                                    portsExplicit: true)
            profiles.append(profile)
        }
        currentProfileID = profile.id
        saveProfiles()
        // 密码一律存：启动时自动连接是默认行为，不再有「记住了但不自动连」这种状态。
        KeychainStore.savePassword(
            password,
            account: KeychainStore.passwordAccount(for: profile)
        )
        // 保存就保存了：连不上的时候也留在列表里，用户改完再试，
        // 「重试」也有个确定的目标可指。
        await connect(profile: profile, password: password)
    }

    /// 发起一次连接。
    ///
    /// 旧版本一上来就 `disconnect()`，于是「新建连接」一旦失败或者卡住，
    /// 原来那台路由器也没了、只能掉回登录页。现在旧会话会一直留到新会话
    /// 握手成功的那一刻才关闭：失败、超时、用户中途停止，都能原样退回上一台。
    /// - Returns: 新会话是否真的连上了。
    @discardableResult
    func connect(profile: RouterProfile, password: String) async -> Bool {
        attemptToken += 1
        let token = attemptToken
        attemptFallback = (sessionProfileID, activePassword, connected)
        attemptTarget = (profile, password)

        connecting = true
        lastConnectFailed = false
        clearError()
        status = "正在连接…"

        let attempt = SSHService()
        attemptService = attempt
        do {
            try await attempt.connect(
                host: profile.host,
                port: profile.port,
                user: profile.user,
                password: password
            )
        } catch {
            finishAttempt(token: token, error: error)
            return false
        }
        // 期间用户点了停止（token 已作废），这个会话直接丢弃。
        guard token == attemptToken else { return false }
        attemptService = nil

        // 握手成功，这之后才真正切换过去。
        ssh.disconnect()
        ssh = attempt
        attemptFallback = nil
        attemptTarget = nil
        connecting = false
        lastConnectFailed = false
        clearError()
        currentProfileID = profile.id
        sessionProfileID = profile.id
        connected = true
        activePassword = password
        lastSuccessfulPoll = Date()
        lastReconnectAttempt = nil
        status = "已连接"
        resetSamplingBaselines()
        // 换了一台路由器：上一台的 CPU / 闪存 / 网络 / 设备一律不能留，
        // 连「已经采到过」的标记一起复位，新页面才会先画占位再淡入。
        resetCollectedData()
        openClash = OpenClashInfo()
        ocStateLoaded = false
        ocStateLoading = false
        ocMetrics = OpenClashMetrics()
        ocMetricsLoaded = false
        ocPanelReachable = false
        await bootstrapRefresh()
        startPolling()
        // 连上时如果正停在网络代理页，同样要补一次访问检测。
        pendingAccessCheck = activePage == .proxy
        return true
    }

    /// 用户点「停止连接」：立刻把状态收回去，别让界面一直等。
    func cancelConnect() {
        guard connecting else { return }
        attemptToken += 1                 // 让这次尝试的收尾逻辑失效
        attemptService?.cancelAttempt()   // 打断卡在 socket 上的连接
        attemptService = nil
        connecting = false
        lastConnectFailed = false
        clearError()
        restoreFallback(cancelled: true)
    }

    private func finishAttempt(token: Int, error: Error) {
        guard token == attemptToken else { return }
        attemptService = nil
        connecting = false
        if case AppError.cancelled = error {
            clearError()
            lastConnectFailed = false
            restoreFallback(cancelled: true)
        } else {
            presentError(describe(error), seconds: 12)
            lastConnectFailed = true
            restoreFallback(cancelled: false)
        }
    }

    /// 回到尝试前的状态。旧会话没被拆掉的话，`connected` 依然是 true，直接可用。
    private func restoreFallback(cancelled: Bool) {
        guard let fallback = attemptFallback else {
            connected = false
            status = cancelled ? "已取消连接" : "连接失败"
            return
        }
        attemptFallback = nil
        guard fallback.connected else {
            // 本来就没连上（登录页/首次连接）：保持选中项不动，让用户接着改地址。
            connected = false
            status = cancelled ? "已取消连接" : "连接失败"
            return
        }
        if let id = fallback.profileID { currentProfileID = id }
        sessionProfileID = fallback.profileID
        activePassword = fallback.password
        connected = true
        lastReconnectAttempt = nil
        lastSuccessfulPoll = Date()
        status = "已连接"
    }

    private func describe(_ error: Error) -> String {
        // 旧版这里把 NSError 的 domain / code 和 `String(describing:)` 一起拼进去，
        // 界面上就是三行「连接超时…\n[OpenWrtMonitor.AppError 0]\nAppError.message(...)」，
        // 又长又不像是给人看的。这里只给一句人话。
        if let app = error as? AppError {
            switch app {
            case .notConnected: return "SSH 会话已断开"
            case .cancelled: return "已取消连接"
            case .message(let text): return text
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return "网络请求失败：\(ns.localizedDescription)"
        }
        let text = ns.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "操作失败，请重试" : text
    }

    /// 统一出口：设置错误并且**自动过期**。
    ///
    /// 以前 `errorMessage` 只在「下一次连接成功」时被清掉，于是连接失败后那行红字
    /// 会一直挂在设置页上，除非退出 App 重进。现在 8 秒后自动淡出，
    /// 用户也可以点右边的叉立刻收掉。
    func presentError(_ message: String, seconds: Double = 8) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        errorMessage = text
        // 顺手镜像一份到弹窗提示：登录页之外没有视图渲染 errorMessage，
        // 在 sheet 里报错就等于静音（v2.1.0「点更新没反应」的根因）。
        notice = Notice(kind: .fail, title: "出错了", detail: text)
        errorExpiry?.cancel()
        errorExpiry = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            if self.errorMessage == text { self.errorMessage = nil }
            if self.notice?.detail == text { self.notice = nil }
        }
    }

    func clearNotice() {
        notice = nil
    }

    func clearError() {
        errorExpiry?.cancel()
        errorExpiry = nil
        errorMessage = nil
    }

    func autoConnectIfPossible() async {
        guard !connected, let profile = currentProfile,
              let password = KeychainStore.loadPassword(
                account: KeychainStore.passwordAccount(for: profile)
              ) else { return }
        await connect(profile: profile, password: password)
    }

    func switchTo(_ profile: RouterProfile) async {
        guard let password = KeychainStore.loadPassword(
            account: KeychainStore.passwordAccount(for: profile)
        ) else {
            presentError("这个连接没有保存密码，请点「编辑」重新填一次")
            return
        }
        currentProfileID = profile.id
        saveProfiles()
        await connect(profile: profile, password: password)
    }

    func saveNewProfile(host: String, port: Int, user: String,
                        password: String, label: String,
                        webPort: Int? = 8080, officialPort: Int? = 80) async {
        await connect(host: host, port: port, user: user, password: password,
                      label: label, webPort: webPort, officialPort: officialPort)
    }

    func updateProfile(_ profile: RouterProfile, host: String, port: Int,
                       user: String, password: String, label: String,
                       webPort: Int?, officialPort: Int?) async {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var updated = profiles[index]
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.host = cleanHost
        updated.port = port
        updated.user = user
        updated.label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.webPort = webPort
        updated.officialPort = officialPort
        updated.portsExplicit = true
        profiles[index] = updated
        currentProfileID = updated.id
        saveProfiles()
        KeychainStore.savePassword(
            password,
            account: KeychainStore.passwordAccount(for: updated)
        )
        await connect(profile: updated, password: password)
    }

    var currentPassword: String? {
        if let activePassword { return activePassword }
        guard let currentProfile else { return nil }
        return KeychainStore.loadPassword(
            account: KeychainStore.passwordAccount(for: currentProfile)
        )
    }

    /// 网页后台的地址（v3.8.2：若连接显式只填了一侧端口，未填的一侧返回 nil）。
    ///
    /// 官方后台与 LuCI 在同一台机器上只是端口不同，路径都是 `/`
    /// （LuCI 的 `/` 会自己 302 到 `/cgi-bin/luci`）。
    func routerWebURL(_ kind: RouterWebKind) -> URL? {
        guard let profile = currentProfile else { return nil }
        let port: Int
        if profile.portsExplicit == true {
            guard let configured = (kind == .official ? profile.configuredOfficialPort : profile.configuredLuciPort) else {
                return nil
            }
            port = configured
        } else {
            port = kind == .official ? profile.officialPortValue : profile.webPortValue
        }
        return URL(string: "http://\(profile.host):\(port)/")
    }

    func deleteProfile(_ profile: RouterProfile) {
        KeychainStore.deletePassword(account: KeychainStore.passwordAccount(for: profile))
        // 删掉的正好是当前会话时，SSH 其实还连着那台：不断开的话界面会停在
        // 「已连接」上，可它已经不在列表里了，重连、刷新、编辑全都指向空。
        let wasSession = profile.id == sessionProfileID
        profiles.removeAll { $0.id == profile.id }
        // 删掉的连接连它上一次的设备名一起清掉，别在偏好里留孤儿键。
        if profileHostnames.removeValue(forKey: profile.id.uuidString) != nil {
            UserDefaults.standard.set(profileHostnames, forKey: Self.profileHostnamesKey)
        }
        if currentProfileID == profile.id {
            currentProfileID = profiles.first?.id
        }
        saveProfiles()
        if wasSession {
            // keepPassword 为真：这个连接的密码上面已经删了，
            // 别让 disconnect 顺手把「新选中的那条」的密码也删掉。
            Task { await disconnect(keepPassword: true) }
        }
    }

    func disconnect(keepPassword: Bool = false) async {
        pollTask?.cancel()
        pollTask = nil
        secondarySuspendCount = 0
        pendingAccessCheck = false
        ssh.disconnect()
        attemptService?.cancelAttempt()
        attemptService = nil
        attemptToken += 1
        attemptFallback = nil
        attemptTarget = nil
        connected = false
        reconnecting = false
        busy = false
        accessChecking = false
        connecting = false
        lastConnectFailed = false
        activePassword = nil
        sessionProfileID = nil
        lastSuccessfulPoll = nil
        lastReconnectAttempt = nil
        status = "未连接"
        resetSamplingBaselines()
        // 断开之后这些状态就不再可信了：留着的话下次连上别的路由器，
        // 代理页会先拿上一台的插件状态和配置列表糊一遍。
        openClash = OpenClashInfo()
        ocStateLoaded = false
        ocStateLoading = false
        ocMetricsLoaded = false
        ocPanelReachable = false
        resetCollectedData()
        if !keepPassword, let profile = currentProfile {
            KeychainStore.deletePassword(account: KeychainStore.passwordAccount(for: profile))
        }
    }

    /// 清掉所有「跟上一台路由器/上一秒」相关的增量基线。
    /// 换会话时必须清零，否则第一轮的速度/CPU 会拿新旧两台做差，蹦出离谱的数字。
    private func resetSamplingBaselines() {
        lastCpuTotal = nil
        lastCpuIdle = nil
        lastCpuDate = nil
        lastRx = nil
        lastTx = nil
        lastNetDate = nil
        lastTickAt = nil
        lastOcPid = ""
        lastOcTicks = nil
        lastOcTotal = nil
        lastOcUploadTotal = nil
        lastOcDownloadTotal = nil
        lastOcTotalDate = nil
    }

    /// 把「从路由器采回来的东西」全部清空（v3.4.10）。
    ///
    /// 以前只有 `logout()` 清了一部分，`disconnect()` / 换连另一台时 `network`、
    /// `flashInfo` 根本没清——网络页会先拿上一台路由器的 IP、SSID、设备名单糊一遍，
    /// 等第一轮采集回来才换掉，看着就是「数字全错了一下又变了」。
    /// `*Loaded` 一起复位，否则新会话的首帧会误以为数据已经有了，占位不出现。
    private func resetCollectedData() {
        stats = OverviewStats()
        flashInfo = FlashInfo()
        routerInfo = RouterInfo()
        devices = []
        network = NetworkInfo()
        history = []
        statsLoaded = false
        sensorsLoaded = false
        flashLoaded = false
        infoLoaded = false
        schedule = ScheduleState()
        scheduleBusy = false
        ledLoaded = false
        ledSupported = false
        ledEnabled = false
        ledBusy = false
        rebootingRouter = false
        dpiSupported = false
        dpiEnabled = false
        dpiState = DpiOverviewState()
        dpiLoading = false
        dpiBusy = false
    }

    /// 有系统浮层（相册选择器 / 裁切页）盖在屏幕上时为真。
    ///
    /// 这期间不做「回前台恢复连接」：换壁纸跟路由器一点关系都没有，而重连会把
    /// 根视图整套换掉——系统选择器被顺手关掉，用户翻相册翻到一半就跳回顶部
    /// （v2.4.11 用户反馈的第一条）。
    ///
    /// 只在 `resumeAfterForeground()` 和下面的 `setModalActive` 里读写，
    /// 不进任何视图的 `body`，所以不会多出一次刷新。
    private var modalActive = false

    /// 供前后台切换回调判断当前是否正盖着系统相册或裁切弹窗（不在视图 body 里读）。
    var isModalActive: Bool { modalActive }

    /// 浮层的开与关都由背景卡报过来。
    func setModalActive(_ value: Bool) {
        guard value != modalActive else { return }
        modalActive = value
        // 收起时把轮询接回来：后台暂停过（pausePolling）就靠这一句续上，
        // 当前页没有周期项时 `startPolling` 自己会直接返回。
        if !value, connected, pollTask == nil { startPolling() }
    }

    /// 回前台：能复用会话就别重连（v3.3.8）。
    ///
    /// 以前这里只有一条路——离开超过 10 秒就直接 `reconnect(force:)`，也就是
    /// 「拆掉旧会话 → 建 TCP → 握手 → 密码认证 → 采集」。可是后台待一两分钟，
    /// iOS 挂起进程**并不会**拆掉已建立的 TCP，SSH 会话多数还活着，上面这套
    /// 纯属白做；而且 `bootstrapRefresh` 会顺手删掉路由器侧那份配置快照，
    /// 网络页下一拍要整段重算（`uci show` + 每个 AP 的 `iw` + 口子 carrier）。
    ///
    /// 现在是三级：
    /// ① 10 秒内：数据是热的，直接接着采；
    /// ② 3 分钟内：先用 0.45 秒探一下会话还在不在，在就直接采（省掉握手 + 认证 + 缓存重算）；
    /// ③ 探不通 / 后台太久：完整重连，失败按 0.4 / 0.9 秒短退避再试两次。
    ///
    /// 第 ③ 步的重试是必须的：回前台那一瞬 Wi-Fi 常常还没重新关联上，第一次 TCP
    /// 直接 ENETUNREACH。旧逻辑一失败就弹红字，还要等 `reconnect` 的 5 秒节流，
    /// 用户看到的就是「切回来要等好几秒才连上」。
    func resumeAfterForeground() async {
        guard connected else { return }
        // 系统浮层盖着：别重连、也别重开轮询，交给浮层收起时那句。
        guard !modalActive else { return }
        // 上一次重连 / 新连接还在跑：让它自己收尾，别插一脚。
        guard !reconnecting, !connecting else { return }
        // 回前台就是要看数据，退避重试用尽的挡板一起拉开。
        autoReconnectPaused = false

        if let lastSuccessfulPoll,
           Date().timeIntervalSince(lastSuccessfulPoll) < 10 {
            startPolling()
            return
        }

        if await probeSessionAlive() {
            // 会话还在：只补当前页的数据。静态信息（型号 / 固件）先不占着界面等，
            // 让它在后台补；配置快照也不删——用户没改过配置，快照就是对的。
            if await bootstrapRefresh(invalidateCache: false, awaitInfo: false) {
                startPolling()
                return
            }
        }

        let delays: [UInt64] = [0, 400, 900]
        for (index, milliseconds) in delays.enumerated() {
            if milliseconds > 0 {
                try? await Task.sleep(nanoseconds: milliseconds * 1_000_000)
            }
            // 期间用户自己断开、或者换了一条连接：别再往老目标上撞。
            guard connected, !connecting else { return }
            if await reconnect(force: true, quiet: index < delays.count - 1) { return }
        }
    }

    /// 回前台先探一下旧 SSH 会话还在不在。
    ///
    /// 探针本身的超时只有 0.45 秒，但 libssh2 在阻塞模式下等 socket 用的是
    /// poll/select，那一步不受 SO_RCVTIMEO 约束——所以这里还要一层墙钟兜底：
    /// 0.8 秒没结果就 `interrupt()` 把 socket 打断（会话本来也要重建，打断不丢东西），
    /// 绝不让界面卡在「等一个不会回来的回包」上。
    ///
    /// 后台超过 3 分钟就不探了：那种情况连接大概率已经被清掉，探失败还要白等
    /// 一个超时窗口，直接完整重连更快。
    private func probeSessionAlive() async -> Bool {
        if let backgroundedAt, Date().timeIntervalSince(backgroundedAt) > 180 {
            return false
        }
        let service = ssh
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await service.probe() }
            group.addTask {
                try? await Task.sleep(nanoseconds: 800_000_000)
                if Task.isCancelled { return false }
                service.interrupt()
                return false
            }
            let answer = await group.next() ?? false
            group.cancelAll()
            return answer
        }
    }

    func manualRefresh() async {
        guard connected else { return }
        // 用户主动刷新 = 明确要再试一次，把「已放弃自动重连」的挡板拉开。
        autoReconnectPaused = false
        if status == "连接中断" || reconnecting ||
            (lastSuccessfulPoll.map { Date().timeIntervalSince($0) > 12 } ?? true) {
            await reconnect(force: true)
            return
        }
        await bootstrapRefresh()
    }

    /// 写完配置后的强制刷新：即便经历重连也要清掉路由器侧慢档快照，确保读回最新配置。
    func forceFreshNetworkRefresh() async {
        guard connected || activePassword != nil else { return }
        autoReconnectPaused = false
        if status == "连接中断" || reconnecting ||
            (lastSuccessfulPoll.map { Date().timeIntervalSince($0) > 12 } ?? true) {
            await reconnect(force: true)
        }
        guard connected else { return }
        await bootstrapRefresh(invalidateCache: true, awaitInfo: false)
    }

    /// 返回这次是否连上了。`false` 既包括「没去连」（正在连别的、密码没取到），
    /// 也包括「连了但失败」——调用方只需要知道「现在能不能用」。
    ///
    /// `quiet` 为真时不弹红字：回前台的重连会连试三次，前两次失败大概率只是
    /// Wi-Fi 还没回来，不该闪一条错误给用户看。
    @ObservationIgnored private var reconnectToken = 0

    /// 用户在「正在恢复连接」弹窗点击取消：立刻打断 SSH 重连并暂停自动重连循环。
    func cancelReconnect() {
        guard reconnecting else { return }
        reconnectToken += 1
        ssh.cancelAttempt()
        reconnecting = false
        autoReconnectPaused = true
        status = "已取消恢复连接"
        clearError()
    }

    @discardableResult
    func reconnect(force: Bool, quiet: Bool = false) async -> Bool {
        // 正在「新建/切换连接」时别插一脚：那会儿 currentProfile 可能已经指向新连接，
        // 抢着重连会把旧会话搅乱。
        guard !reconnecting, !connecting, let profile = currentProfile else { return false }
        if !force, let lastReconnectAttempt,
           Date().timeIntervalSince(lastReconnectAttempt) < 5 {
            return false
        }
        guard let password = activePassword ?? KeychainStore.loadPassword(
            account: KeychainStore.passwordAccount(for: profile)
        ) else {
            return false
        }

        reconnectToken += 1
        let token = reconnectToken
        lastReconnectAttempt = Date()
        reconnecting = true
        // 先把旧 socket 打断（v3.3.8）：上一次采集可能正卡在读写里，而所有 SSH
        // 操作排在同一条串行队列上。不打断的话，`connect` 的 block 要排在它后面，
        // 界面白转十几秒——「回前台重连很慢」有一半是这么来的。
        ssh.interrupt()
        do {
            try await ssh.connect(
                host: profile.host,
                port: profile.port,
                user: profile.user,
                password: password
            )
            guard token == reconnectToken else { return false }
            activePassword = password
            sessionProfileID = profile.id
            connected = true
            // 新会话刚建好，配置快照不用删（用户没在旁边改过路由器），
            // 静态信息也不占着「正在恢复连接」的时间，交给后台补。
            await bootstrapRefresh(invalidateCache: false, awaitInfo: false)
            guard token == reconnectToken else { return false }
            startPolling()
            reconnecting = false
            lastReconnectAttempt = nil
            status = "已连接"
            autoReconnectPaused = false
            clearError()
            return true
        } catch {
            guard token == reconnectToken else { return false }
            reconnecting = false
            status = "连接中断"
            if !quiet {
                presentError(describe(error), seconds: 12)
            }
            if connected {
                startPolling()
            }
            return false
        }
    }

    func logout() async {
        await disconnect(keepPassword: false)
        for profile in profiles {
            KeychainStore.deletePassword(account: KeychainStore.passwordAccount(for: profile))
        }
        profiles = []
        currentProfileID = nil
        saveProfiles()
        // 连接都清空了，设备名也没了归属，一并抹掉。
        profileHostnames = [:]
        UserDefaults.standard.removeObject(forKey: Self.profileHostnamesKey)
        resetCollectedData()
    }

    // MARK: - SSH

    func execute(_ command: String, timeout: TimeInterval = 30) async throws -> String {
        try await ssh.execute(command, timeout: timeout)
    }

    func executeStreaming(
        _ command: String,
        timeout: TimeInterval = 90,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try await ssh.executeStreaming(command, timeout: timeout, onLine: onLine)
    }

    func executeData(
        _ command: String,
        timeout: TimeInterval = 60,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Data {
        try await ssh.executeData(command, timeout: timeout, onProgress: onProgress)
    }

    func executeToFile(
        _ command: String,
        destination: URL,
        timeout: TimeInterval = 240,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Int64 {
        try await ssh.executeToFile(command, destination: destination, timeout: timeout, onProgress: onProgress)
    }

    func executeWithStdin(
        _ command: String,
        input: Data,
        timeout: TimeInterval = 240,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> String {
        try await ssh.executeWithStdin(command, input: input, timeout: timeout, onProgress: onProgress)
    }

    func dismissProxyLog() {
        guard let session = proxyLogSession, !session.phase.isRunning else { return }
        proxyLogSession = nil
    }

    // MARK: - Polling
    //
    // 采集跟着页面走：只有当前标签页要用的数据才会被采集，切到设置页就完全停下，
    // 路由器不用替一个看不见的界面干活。同一次刷新里的所有项拼成**一条**命令、
    // 一个 shell 跑完，全部以 nice -n 19 执行，所以进程数不会随项数增加。

    /// 当前页面要采集的数据项。
    var activeItems: [PollItem] {
        PollConfiguration().items(on: activePage)
    }

    /// 当前页面上会反复采集的项（OpenClash 配置只在进页面时取一次）。
    private var periodicItems: [PollItem] {
        activeItems.filter(\.isPeriodic)
    }

    /// 切换标签页：立刻为这一页取一次数据，然后按新的一组项继续轮询。
    func setActivePage(_ page: AppPage) {
        guard page != activePage else { return }
        // 离开网络代理页就把还没跑的自动检测作废，别在别的页面上偷偷跑 curl。
        pendingAccessCheck = page == .proxy
        activePage = page
        // v3.8.14：每次切到设置页都把指示灯状态重读一次。用户可能在网页后台（或别的设备上）
        // 关过灯，而设置页不会常驻轮询这一项，不重读就一直显示旧状态。
        if page == .settings {
            Task { await self.refreshLedState() }
        }
        // 上一页的轮询先停下：切页的空窗里不该还在采别的数据。
        pollTask?.cancel()
        pollTask = nil
        guard connected else { return }
        guard page == .proxy else {
            startPolling(refreshNow: true)
            return
        }
        // 先单独问一次 OpenClash 状态，拿到就画按钮，然后才开周期采集。
        //
        // 这一条只有 pidof + 几次 uci，比那条要 curl 内核接口的指标命令快一个数量级；
        // 混在一起跑，就会出现「流量已经动起来了、启动/关闭/重启还不见」的样子。
        ocStateLoading = true
        Task {
            await self.runOpenClashProbe()
            // 探针跑完时用户可能已经切走了：那就别再按「代理页」的节奏重开轮询，
            // 目标页自己的 startPolling 已经在跑了。
            guard self.activePage == .proxy else { return }
            self.startPolling(refreshNow: true)
            // v2.4.22：配置已经读回来了，顺手把订阅流量也拉一次——
            // 用户不该为了看几个数字先点一次刷新。
            // v2.4.25：改成延迟 2 秒排队，先把落盘缓存画出来再更新。
            self.scheduleAutoLoadSubscriptionUsage()
        }
    }

    /// 只问「装没装、跑的哪个模式、有哪些配置」，不碰流量。
    ///
    /// 它决定网络代理页顶部那两排按钮和配置条能不能画出来。
    /// 失败不弹红字——大概率只是 SSH 通道正忙着，下一轮轮询会自己补上。
    private func runOpenClashProbe() async {
        defer { ocStateLoading = false }
        try? await runItems([.clashState])
    }

    /// 轮询循环：固定间隔，跑的永远是当前页面的那一组数据。
    ///
    /// 切页后的「立刻取一次」曾经和循环的第一拍紧挨着跑——两轮之间只隔了几十毫秒，
    /// 而 CPU / 网速都是拿两次读数做差算的，短窗口算出来的就是噪声，于是每点一次
    /// 概览，CPU 就蹦到 100%。现在先取一次、睡满一个间隔，再进循环。
    private func startPolling(refreshNow: Bool = false) {
        pollTask?.cancel()
        pollTask = nil
        guard secondarySuspendCount == 0 else { return }
        guard !periodicItems.isEmpty else { return }
        // 上一轮刚跑完（比如切页切得很快）就不再插队，直接进循环。
        let justPolled = lastTickAt.map { Date().timeIntervalSince($0) < 0.8 } ?? false
        // 但「只取一次」的那项不能跟着一起挡：上一轮跑的是别的页面的周期采集，
        // 挡掉之后 OpenClash 的状态和配置列表就一直是空的，按钮要等一整轮才出来。
        let needOnce = activePage == .proxy && !ocStateLoaded
        let immediate = refreshNow && (!justPolled || needOnce)
        pollTask = Task { [weak self] in
            guard let self else { return }
            if immediate {
                // 让出 120ms 给 Tab 切换/导航首帧完成绘制，避免在动画当帧抢占主线程。
                try? await Task.sleep(for: .milliseconds(120))
                if Task.isCancelled { return }
                await self.pollTick(includeOnce: true)
                if Task.isCancelled { return }
            }
            while !Task.isCancelled {
                let interval = self.pollSeconds
                // 刚采过（切页那一拍、或者连接后的首次填充）就把这一拍等满，
                // 绝不在一个间隔里连着采两次。
                if let last = self.lastTickAt {
                    let wait = interval - Date().timeIntervalSince(last)
                    if wait > 0.2 { try? await Task.sleep(for: .seconds(wait)) }
                }
                if Task.isCancelled { return }
                let started = Date()
                // 状态探针要是没跑成（通道当时正忙），每一拍都捎上它，
                // 直到拿到为止——否则按钮会一直缺着，直到下次切页。
                await self.pollTick(includeOnce: self.activePage == .proxy && !self.ocStateLoaded)
                if Task.isCancelled { return }
                // 这一轮本身要花时间（/traffic 是流式接口，至少一秒才吐第一行），
                // 把耗时从间隔里扣掉，实际刷新节奏才和用户设置的一致。
                let remaining = interval - Date().timeIntervalSince(started)
                try? await Task.sleep(for: .milliseconds(Int(max(0.25, remaining) * 1000)))
            }
        }
    }

    /// 进入不需要父页 2 秒轮询的二级页时暂停后台轮询，
    /// 避免 push/pop 动画期间底栈页面同步重绘卡顿，也避免抢占 SSH 串行通道。
    func pushSecondarySuspend() {
        secondarySuspendCount += 1
        if secondarySuspendCount == 1 {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    /// 退出二级页后按引用计数恢复父页轮询。
    func popSecondarySuspend() {
        secondarySuspendCount = max(0, secondarySuspendCount - 1)
        if secondarySuspendCount == 0, connected {
            startPolling(refreshNow: false)
        }
    }

    /// App 进入后台时停掉轮询，回前台由 resumeAfterForeground() 重新拉起。
    ///
    /// 注意：**这里不记「离开时刻」**。`pausePolling` 也被「无线重载」那条恢复流程
    /// 在**前台**调用，记进去会让回前台的判断误以为刚离开过。
    /// 真正退后台由 `markBackgrounded()` 单独记。
    func pausePolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// 记下「刚退到后台」的时刻（v3.3.8）：回前台据此决定探旧会话还是直接重连。
    func markBackgrounded() {
        backgroundedAt = Date()
    }

    /// 连接后的首次填充：先取当前页面的数据（界面立刻有数字），再补静态信息。
    ///
    /// `invalidateCache`：是否先删掉路由器侧的配置面快照。只在「刚建立会话」
    /// 「用户点了刷新」「写完配置」时为真——删了下一拍要整段重算（`uci show` +
    /// 每个 AP 的 `iw` + 网口 carrier，网络页实测要多花几百毫秒）。
    /// 回前台复用旧会话时传 false：用户没改过配置，那份快照就是对的。
    ///
    /// `awaitInfo`：静态信息（型号 / 固件 / 核数）要不要等。为 false 时丢到后台补，
    /// 让「正在恢复连接」的浮层在数据到手的瞬间就能撤掉。
    ///
    /// 返回数据是否取到了；调用方（回前台复用会话那条路）失败时还要接着重连。
    @discardableResult
    private func bootstrapRefresh(invalidateCache: Bool = true,
                                  awaitInfo: Bool = true) async -> Bool {
        if invalidateCache {
            // 先扔掉路由器上那份「配置面快照」（v3.1.6，见 `.network` 脚本里的慢档缓存）。
            // 不扔的话，改完信道或 SSID 可能要等十几秒界面才对。失败就拿旧快照，不影响功能。
            _ = try? await execute("rm -f /tmp/.opwrt-mon-cfg /tmp/.opwrt-mon-n", timeout: 10)
        }
        do {
            try await runItems(activeItems)
            lastTickAt = Date()
            lastSuccessfulPoll = Date()
        } catch {
            status = "连接中断"
            return false
        }
        if awaitInfo {
            await refreshInfo()
        } else {
            Task { await self.refreshInfo() }
        }
        return true
    }

    /// 一轮：把当前页面要采集的项拼成一条命令发出去。
    /// includeOnce 为真时连「只在进页面时取」的项一起跑（切页后的第一轮）。
    private func pollTick(includeOnce: Bool = false) async {
        guard connected else { return }
        var items = includeOnce ? activeItems : periodicItems
        // 进页面时那条独立的探针已经问过（或正在问）状态了，这一拍不用再问一遍。
        if includeOnce, ocStateLoaded || ocStateLoading {
            items = items.filter { $0 != .clashState }
        }
        guard !items.isEmpty else { return }
        lastTickAt = Date()
        do {
            try await runItems(items)
            lastSuccessfulPoll = Date()
            if !connecting, status != "已连接" { status = "已连接" }
            // 网络代理页：第一次拿到状态之后，顺手跑一次访问检测，
            // 省得进页面还得自己点一下「重新检测」。
            if activePage == .proxy, pendingAccessCheck {
                pendingAccessCheck = false
                Task { await self.checkAccess(silent: true) }
            }
        } catch {
            // 正在连新连接时，旧会话的报错别去动界面状态。
            if connecting { return }
            status = "连接中断"
            // `autoReconnectPaused`：退避重试用尽后就不再从每一拍采集里反复发起重连，
            // 否则就是「失败→重连→失败」的无限循环，界面一直转圈（见 reloadWireless）。
            if !reconnecting, !autoReconnectPaused, activePassword != nil {
                Task { _ = await self.reconnect(force: false) }
            }
        }
    }

    /// 跑一组数据项。OpenClash 状态和它的指标必须分成两条命令：
    /// 指标里要用的端口和密钥，来自状态查询的结果。
    /// 每条命令的字节数有硬上限（见 `commandBudget`），超了会自动再切一块。
    private func runItems(_ items: [PollItem]) async throws {
        guard !items.isEmpty else { return }
        let stateItems = items.filter { $0 == .clashState }
        let otherItems = items.filter { $0 != .clashState }
        if !stateItems.isEmpty {
            apply(try await sections(for: stateItems), items: stateItems)
        }
        if !otherItems.isEmpty {
            apply(try await sections(for: otherItems), items: otherItems)
        }
    }

    /// 跑一组项（自动按 `commandBudget` 切块），把各块的输出并回同一张 section 表。
    private func sections(for items: [PollItem]) async throws -> [String: String] {
        var merged: [String: String] = [:]
        for cmd in commands(for: items) {
            for (key, value) in parseSections(try await execute(cmd)) {
                merged[key] = value
            }
        }
        return merged
    }

    private func apply(_ sections: [String: String], items: [PollItem]) {
        let hasCore = items.contains(.core)
        let hasSensors = items.contains(.sensors)
        if hasCore || hasSensors {
            var nextStats = stats
            if hasCore {
                applyCore(sections, into: &nextStats)
                // 只有真读到 `STAT` 才算「这一块有了」。空段说明这一拍命令没跑通，
                // 保持 false 让占位继续盖着，别先画一版 0% 再纠正。
                if !statsLoaded, !firstLine(sections["STAT"] ?? "").isEmpty { statsLoaded = true }
            }
            if hasSensors {
                updateSensors(temp: sections["TEMP"] ?? "",
                              fan: sections["FAN"] ?? "",
                              pwm: sections["FANPWM"] ?? "",
                              into: &nextStats)
                // 无温度/风扇传感器的机型，节点存在但输出为空——只要拿到段就收口，不再一直画占位。
                if !sensorsLoaded, (sections["TEMP"] != nil || sections["FAN"] != nil) { sensorsLoaded = true }
            }
            if nextStats != stats { stats = nextStats }
            if hasCore { appendHistory() }
        }
        if items.contains(.flash) {
            updateFlash(sections["FLASH"] ?? "")
            // 闪存读不到内容时 `updateFlash` 会原样返回；但「问过、确实没有」
            // 也要收口，否则卡片会一直挂着占位。段存在就算问过了。
            if !flashLoaded, sections["FLASH"] != nil { flashLoaded = true }
        }
        if items.contains(.devices) { updateDevices(sections) }
        if items.contains(.network) { applyNetwork(sections) }
        if items.contains(.clashState) {
            let info = parseOpenClashInfo(sections, current: openClash)
            if info != openClash { openClash = info }
        }
        if items.contains(.clashTraffic) || items.contains(.clashConnections) {
            applyClashPresence(sections)
            applyMetrics(sections)
        }
    }

    /// 指标脚本里自带 pidof 和面板端口，所以每轮都能自己确认运行状态，
    /// 不用等状态档先跑过——旧版这里就是「流量和内核状态一直不更新」的根源。
    private func applyClashPresence(_ sections: [String: String]) {
        var info = openClash
        let state = firstLine(sections["OCSTATE"])
        if !state.isEmpty {
            info.installed = ["running", "stopped", "installed"].contains(state)
            info.running = state == "running"
            // 插件确实不存在时，就不用再等状态查询了：结果已经是确定的。
            if state == "missing" { ocStateLoaded = true }
        }
        if let port = Int(firstLine(sections["OCPORT"])), port > 0 {
            info.panelPort = port
        }
        if sections["OCSECRET"] != nil {
            info.secret = firstLine(sections["OCSECRET"])
        }
        info.panelURL = buildPanelURL(info)
        // 每 2 秒都会走到这里，但「内核还停着、端口没变、地址没变」是常态：
        // 值一样就不赋值，省掉一次无谓的界面重算（见 `OpenClashInfo` 的注释）。
        if info != openClash { openClash = info }
    }

    private func applyCore(_ sections: [String: String], into stats: inout OverviewStats) {
        updateCPU(sections["STAT"] ?? "", into: &stats)
        updateMemory(sections["MEMINFO"] ?? "", into: &stats)
        let wan = parseWanDevice(sections["ROUTE"] ?? "")
        if !wan.isEmpty, wan != stats.wanDevice {
            stats.wanDevice = wan
            lastRx = nil
            lastTx = nil
            lastNetDate = nil
        }
        updateNetwork(sections["DEV"] ?? "", into: &stats)
        if let value = firstLine(sections["UPTIME"]).split(separator: " ").first,
           let uptime = Double(value) {
            stats.uptime = uptime
        }
        let loadValues = firstLine(sections["LOADAVG"])
            .split(separator: " ")
            .compactMap { Double($0) }
        if loadValues.count >= 1 { stats.load = loadValues[0] }
        if loadValues.count >= 2 { stats.load5 = loadValues[1] }
        if loadValues.count >= 3 { stats.load15 = loadValues[2] }
    }

    /// 网络页：把一轮采集拆成 `NetworkInfo`。
    ///
    /// 从上一份开始改、而不是每次都新建：局部失败时（比如某一拍 `ubus` 没回话）
    /// 已经画出来的 IP、频段不会被清成空字符串——那种「数字闪一下没了」比不刷新更难受。
    /// 频段和端口是这一轮的实测结果，每拍整体替换（接口真的消失了就该消失）。
/// 一个无线接口（`wifi-iface`）的配置面信息：属于哪个 radio、SSID、加密、开关。
///
/// 单独放文件级而不是写进函数里：`applyNetwork` 里还有嵌套函数要返回它，
/// 局部类型 + 嵌套返回值的组合在不同 Swift 版本上行为不一致，别省这几行。
private struct NetVap {
    var section = ""
    var radio = ""
    var ssid = ""
    var ifname = ""
    var encryption = ""
    var mode = "ap"
    var disabled = false
    var guest = false
    /// `network` 指向的 netifd 接口名（`lan` / `guest` / `iot` / `wwan`）。
    /// 访客与 IoT 在 GL 固件里就是靠它区分的，比 `guest=1` 那种选项可靠。
    var network = ""
    /// 802.11 multi-AP 的**回程 BSS**（`multi_ap=1`）。4.11.0 起固件会给每个 radio
    /// 预置一条 `bbss5g`（SSID 叫 `bh-`、隐藏、`wds=1`），它是给 mesh 回程用的隧道，
    /// 不是用户能连的网络，混进主网络就会多出一行「5 GHz bh-」。
    /// 主 AP 自己是 `multi_ap=2`，旧固件干脆没有这个字段——两种情况都不会被误杀。
    var backhaul = false
}

    /// 网络页：把一轮采集拆成 `NetworkInfo`（v2.6.8 按官方 App 的字段重做）。
    ///
    /// 从上一份开始改、而不是每次都新建：某一拍 `ubus` 没回话时，已经画出来的 IP
    /// 不会被清成空——数字闪一下没了比不刷新更难受。频段、端口、客户端是实测结果，
    /// 每拍整体替换（接口真的消失了就该消失）。
    /// 解析中继：配置面 `uci show repeater` + 状态面 `ubus call repeater status`。
    ///
    /// `uci show repeater` 的形状：
    /// ```
    /// repeater.@main[0].auto='1'          ← 0 不切换 / 1 自动切换 / 2 仅没网自动切换
    /// repeater.@main[0].lock_band=''      ← 频段选择，空 = 自动
    /// repeater.@network[0].ssid='@xxx'    ← 一条条已保存的上级网络
    /// repeater.@network[0].selected='1'   ← 标了这条是当前在用的
    /// ```
    private func parseRepeater(config: String?, status: String?, modem: String?,
                               usb: String? = nil) -> RepeaterInfo {
        var info = RepeaterInfo()

        // ---- 配置面 ----
        var main: [String: String] = [:]
        var nets: [Int: [String: String]] = [:]
        var order: [Int] = []
        for line in (config ?? "").split(separator: "\n") {
            let text = String(line).trimmingCharacters(in: .whitespaces)
            guard let equal = text.firstIndex(of: "=") else { continue }
            let key = String(text[..<equal])
            var value = String(text[text.index(after: equal)...])
            if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
                value = String(value.dropFirst().dropLast())
            }
            if key.hasPrefix("repeater.@main[0].") {
                main[String(key.dropFirst("repeater.@main[0].".count))] = value
            } else if key.hasPrefix("repeater.@network[") {
                let rest = key.dropFirst("repeater.@network[".count)
                guard let close = rest.firstIndex(of: "]") else { continue }
                let index = Int(rest[..<close]) ?? 0
                let name = String(String(rest[rest.index(after: close)...]).dropFirst())
                if nets[index] == nil {
                    nets[index] = [:]
                    order.append(index)
                }
                nets[index]?[name] = value
            }
        }

        info.enabled = main["disabled"] != "1"
        info.switchMode = Int(main["auto"] ?? "") ?? 1
        info.smartReconnect = main["smart_reconnect"] == "1"
        info.lockBand = main["lock_band"] ?? ""

        for index in order {
            let values = nets[index] ?? [:]
            var saved = RepeaterSavedNetwork()
            saved.ssid = values["ssid"] ?? ""
            saved.bssid = values["bssid"] ?? ""
            saved.key = values["key"] ?? ""
            saved.selected = values["selected"] == "1"
            info.saved.append(saved)
        }

        // 当前在用的那一条：标了 `selected` 的优先，都没有就取第一条。
        let activeIndex = order.first(where: { (nets[$0]?["selected"] ?? "") == "1" }) ?? order.first
        if let activeIndex, let values = nets[activeIndex] {
            info.ssid = values["ssid"] ?? ""
            info.key = values["key"] ?? ""
            info.bssid = values["bssid"] ?? ""
            info.disguise = values["disguise"] == "1"
            info.autoPortal = values["auto_portal"] == "1"
            let mac = parseRepeaterMAC(values["macaddr"] ?? "")
            info.macMode = mac.mode
            info.macAddress = mac.address
        }

        // ---- 状态面 ----
        if let object = json(status) {
            let liveSSID = (object["ssid"] as? String) ?? ""
            if !liveSSID.isEmpty { info.ssid = liveSSID }
            info.state = (object["state_s"] as? String) ?? ""
            info.signal = Int((object["signal"] as? Double) ?? 0)
            info.channel = Int((object["channel"] as? Double) ?? 0)
            info.band = (object["band"] as? String) ?? ""
            info.currentBSSID = (object["bssid"] as? String) ?? ""
            if let ipv4 = object["ipv4"] as? [String: Any],
               let dns = ipv4["dns"] as? [String] {
                info.dns = dns
            }
            // 运行中的配置比 uci 更准（刚改过还没 commit 时也是这个值）。
            if let live = object["config"] as? [String: Any] {
                if let value = live["disguise"] as? Bool { info.disguise = value }
                if let value = live["auto_portal"] as? Bool { info.autoPortal = value }
                if let liveKey = live["key"] as? String, !liveKey.isEmpty { info.key = liveKey }
                if let mac = live["macaddr"] as? [String: Any] {
                    if let mode = mac["mode"] as? String { info.macMode = mode }
                    if let address = mac["macaddr"] as? String { info.macAddress = address }
                }
            }
        }

        // ---- 蜂窝 ----
        if let object = json(modem), let list = object["modems"] as? [Any] {
            info.modemPresent = !list.isEmpty
        }

        // ---- USB 热点共享 ----
        //
        // 每行是 `USB|网卡|有IP(0/1)|IPv4|-|-`，由采集脚本从
        // `/sys/class/net/*/device/../idVendor` 认出来（有 idVendor 就是挂在 USB 上的
        // 网卡，`eth0` 这类平台设备没有）。**只取第一条**：一台机器同时插两根数据线
        // 共享的情况没意义，官方网页那页也只让其选一个设备。
        for line in (usb ?? "").split(separator: "\n") {
            let text = String(line).trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("USB|") else { continue }
            let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 6 else { continue }
            var device = UsbUplink()
            device.name = parts[1]
            device.ip = parts[3] == "-" ? "" : parts[3]
            device.manufacturer = parts[4] == "-" ? "" : parts[4]
            device.product = parts[5] == "-" ? "" : parts[5]
            info.usbUplink = device
            break
        }
        return info
    }

    /// `r,FA:59:BE:E0:01:B1` → 模式 random、地址 FA:59:BE:E0:01:B1；
    /// `c,…` 是克隆，空的是出厂。固件里那行正则就是 `^(%w+),(.+)`。
    private func parseRepeaterMAC(_ raw: String) -> (mode: String, address: String) {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard let comma = text.firstIndex(of: ",") else {
            if let valid = RepeaterInfo.normalizedMAC(text) {
                return ("manual", valid)
            }
            return ("default", text)
        }
        let prefix = String(text[..<comma])
        let address = String(text[text.index(after: comma)...])
        switch prefix {
        case "r": return ("random", address)
        case "c": return ("clone", address)
        case "m": return ("manual", address)
        default: return ("default", address)
        }
    }

    private func applyNetwork(_ sections: [String: String]) {
        guard !sections.isEmpty else { return }
        var info = network
        info.loaded = true

        // ---- 出口：默认路由落在哪个接口，那一路才是真在联网的 ----
        //
        // v2.6.7 只认 `network.interface.wan`。这台机器 WAN 口空着、上网走 5G 中继
        // （`apclii0`），于是整页写着「未连接」——用户说的「数据有问题」就是这个。
        // 现在先看 `ip route` 的默认 dev，再拿它比对 wan / wwan 的 `l3_device`；
        // 中继、以太网、双 WAN（secondwan）都能认对。
        let defdev = firstLine(sections["DEFDEV"])
        let wanStatus = json(sections["WANST"])
        let wwanStatus = json(sections["WWANST"])
        // 热点共享（v3.2.2）：`network.tethering` 存在时才有这一段，没连过就是空的。
        let tethStatus = json(sections["TETHST"])

        func l3(_ object: [String: Any]?) -> String {
            guard let value = object?["l3_device"] as? String, !value.isEmpty else { return "" }
            return value
        }
        func deviceOf(_ object: [String: Any]?) -> String {
            guard let value = object?["device"] as? String, !value.isEmpty else { return "" }
            return value
        }
        func isUp(_ object: [String: Any]?) -> Bool {
            (object?["up"] as? Bool) ?? false
        }

        var chosen: UplinkKind = .none
        var status: [String: Any]?
        if !defdev.isEmpty, l3(wwanStatus) == defdev {
            chosen = .repeater
            status = wwanStatus
        } else if !defdev.isEmpty, l3(wanStatus) == defdev {
            chosen = .wired
            status = wanStatus
        } else if !defdev.isEmpty, l3(tethStatus) == defdev {
            chosen = .tethering
            status = tethStatus
        } else if isUp(wanStatus) {
            chosen = .wired
            status = wanStatus
        } else if isUp(wwanStatus) {
            chosen = .repeater
            status = wwanStatus
        } else if isUp(tethStatus) {
            // 中继与有线都没起来、只剩手机热点共享在顶着（v3.2.2 加）。
            chosen = .tethering
            status = tethStatus
        }

        info.uplink = status == nil ? UplinkKind.none : chosen
        if let object = status {
            info.uplinkProto = (object["proto"] as? String) ?? info.uplinkProto
            let dev = l3(object)
            if !dev.isEmpty { info.uplinkIfname = dev }
            if let list = object["ipv4-address"] as? [[String: Any]],
               let first = list.first,
               let address = first["address"] as? String,
               !address.isEmpty {
                info.uplinkIP = address
            }
            if let servers = object["dns-server"] as? [String], !servers.isEmpty {
                info.uplinkDNS = servers
            }
            if let uptime = number(object["uptime"]) { info.uplinkUptime = uptime }
            if let routes = object["route"] as? [[String: Any]] {
                for route in routes where (route["target"] as? String) == "0.0.0.0" {
                    if let hop = route["nexthop"] as? String, !hop.isEmpty {
                        info.uplinkGateway = hop
                        break
                    }
                }
            }
        } else {
            info.uplinkIP = ""
            info.uplinkGateway = ""
        }

        info.wanUp = isUp(wanStatus)
        if let wanObject = wanStatus,
           let list = wanObject["ipv4-address"] as? [[String: Any]],
           let first = list.first,
           let address = first["address"] as? String {
            info.wanLiveIP = address
        } else {
            info.wanLiveIP = ""
        }
        if let wanObject = wanStatus,
           let routes = wanObject["route"] as? [[String: Any]],
           let def = routes.first(where: { ($0["target"] as? String) == "0.0.0.0" }),
           let hop = def["nexthop"] as? String {
            info.wanLiveGateway = hop
        } else {
            info.wanLiveGateway = ""
        }

        // ---- 实时速率：GL 自己算好的字节/秒 ----
        // 比「两次 /proc/net/dev 求差」稳：差值的分母是本机轮询间隔，
        // 手机锁屏一阵再回来，第一拍必然算出一个离谱的大数。
        if let speed = json(sections["WANSPD"]) {
            info.rxSpeed = number(speed["speed_rx"]) ?? 0
            info.txSpeed = number(speed["speed_tx"]) ?? 0
        }

        // ---- 出口累计流量 + 连接数 ----
        // 流量直接读网口计数器（自开机累计，重启归零）；连接数读 conntrack 行数。
        // 这两个都是「官方 App 有、我们之前没有」的字段，用户 2026-11-15 说数据不够。
        let traffic = (sections["TRAFFIC"] ?? "")
            .split(whereSeparator: { $0 == "\n" || $0 == " " })
            .compactMap { Double($0) }
        if traffic.count >= 2 {
            info.wanRxTotal = traffic[0]
            info.wanTxTotal = traffic[1]
        }
        if let value = Int(firstLine(sections["CONN"])) { info.connections = value }

        // ---- 中继上游：SSID / 信号 / 协商速率 ----
        // 官方 App 的中继卡就是「已连接的网络 + 信号 + 频段」，这里照抄。
        if chosen == .repeater {
            let upstream = sections["UPWIFI"] ?? ""
            for rawLine in upstream.split(separator: "\n") {
                let line = String(rawLine)
                if let range = line.range(of: "ESSID: ") {
                    let value = String(line[range.upperBound...])
                        .trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: "\"", with: "")
                    if !value.isEmpty { info.upstreamSSID = value }
                }
                if let range = line.range(of: "Signal: ") {
                    let head = String(line[range.upperBound...]).split(separator: " ").first.map(String.init) ?? ""
                    if let value = Int(head) { info.upstreamSignal = value }
                }
                if let range = line.range(of: "Bit Rate: ") {
                    info.upstreamRate = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                if let range = line.range(of: "Channel: ") {
                    let rest = String(line[range.upperBound...])
                    if let channel = rest.split(separator: " ").first.map(String.init), !channel.isEmpty {
                        info.upstreamChannel = "CH \(channel)"
                    }
                }
                // 频宽单独认一行（v3.1.6）：`iwinfo` 是把 `Channel:` 和 `HT Mode:` 印在
                // 同一行上的，所以原来这段嵌在 Channel 的判断里；换成 `iw` 之后由 shell
                // 拆成两行输出，嵌套判断就永远进不去了（频宽会一直空着）。
                if let ht = line.range(of: "HT Mode: ") {
                    info.upstreamWidth = widthDigits(String(line[ht.upperBound...]))
                }
            }

            // 信号：`iwinfo apclii0 info` 在新驱动上（4.11.0）恒报 `0 dBm`，
            // 真值只在 `iw dev apclii0 station dump` 里。v3.1.6 起脚本直接用 `iw`
            // 取信号（UPWIFI 里就有 `Signal:`），所以正常不会走到这里；
            // 这一段留着给旧快照 / 旧固件兜底，读到 0 就用 `@@UPSTA` 补。
            if info.upstreamSignal == 0 {
                let raw = (sections["UPSTA"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let head = raw.split(separator: " ").first.map(String.init) ?? ""
                if let value = Int(head), value != 0 {
                    info.upstreamSignal = value
                }
            }
        } else {
            info.upstreamSSID = ""
            info.upstreamSignal = 0
            info.upstreamRate = ""
            info.upstreamChannel = ""
            info.upstreamWidth = ""
        }

        // ---- 局域网 ----
        if let lan = json(sections["LANST"]),
           let list = lan["ipv4-address"] as? [[String: Any]],
           let first = list.first,
           let address = first["address"] as? String,
           !address.isEmpty {
            info.lanIP = address
            if let mask = number(first["mask"]) { info.lanMask = String(Int(mask)) }
        }
        if let count = Int(firstLine(sections["LEASEN"])) { info.leaseCount = count }

        let net = uciValues(sections["NETCFG"])
        if info.lanIP.isEmpty, let value = net["network.lan.ipaddr"] { info.lanIP = value }
        if info.lanMask.isEmpty, let value = net["network.lan.netmask"] { info.lanMask = value }
        if info.uplinkProto.isEmpty { info.uplinkProto = net["network.wan.proto"] ?? "" }

        // 以太网的「怎么拿地址」（v3.3.13）：官方 App 有一整页管这个，
        // 数据源就是 `network.wan` 这几个键，中继在用时也照样能读能改。
        info.wanProto = net["network.wan.proto"] ?? "dhcp"
        info.wanIP = net["network.wan.ipaddr"] ?? ""
        info.wanMask = net["network.wan.netmask"] ?? ""
        info.wanGateway = net["network.wan.gateway"] ?? ""
        info.wanDNS = net["network.wan.dns"] ?? ""
        info.wanDisabled = net["network.wan.disabled"] == "1"
        info.wwanDisabled = net["network.wwan.disabled"] == "1"

        let dhcp = uciValues(sections["DHCPCFG"])
        info.dhcpStart = dhcp["dhcp.lan.start"] ?? info.dhcpStart
        info.dhcpLimit = dhcp["dhcp.lan.limit"] ?? info.dhcpLimit
        info.dhcpLease = dhcp["dhcp.lan.leasetime"] ?? info.dhcpLease

        // ---- 物理网口 ----
        var ports: [NetPortInfo] = []
        for (key, body) in sections where key.hasPrefix("PORT ") {
            let name = String(key.dropFirst("PORT ".count))
            let tokens = body.split(whereSeparator: { $0 == " " || $0 == "\n" })
            let carrier = tokens.first.flatMap { Int($0) } ?? 0
            let speed = tokens.count > 1 ? (Int(tokens[1]) ?? 0) : 0
            let duplex = tokens.count > 2 ? String(tokens[2]) : ""
            ports.append(NetPortInfo(name: name, role: "LAN", up: carrier == 1,
                                     speed: speed, duplex: duplex))
        }

        // WAN 是哪一块网口：ubus 的 `device` → UCI 的 `network.wan.device` → 固件默认 eth0。
        // 只用来给端口贴角色标签，认不出来也只是标成 LAN，不影响任何数值。
        var wanName = deviceOf(wanStatus)
        if wanName.isEmpty { wanName = net["network.wan.device"] ?? "" }
        if !ports.contains(where: { $0.name == wanName }),
           ports.contains(where: { $0.name == "eth0" }) {
            wanName = "eth0"
        }
        for index in ports.indices where ports[index].name == wanName {
            ports[index].role = "WAN"
        }
        // 「WAN 口插没插线」必须按**角色**算，不能按 `ubus` 报的 device 算：
        // WAN 口空着时 netifd 那个接口压根没有 status（这台机器实测
        // `ubus call network.interface.wan status` 返回空），`deviceOf` 便是 ""，
        // 于是一条都匹配不上，wanCable 永远是 false——插了线也报「未插网线」。
        // 角色的判定上面已经兜了三层（ubus device → uci device → eth0），更可靠。
        info.wanCable = ports.first { $0.role == "WAN" }?.up ?? false
        ports.sort { left, right in
            if (left.role == "WAN") != (right.role == "WAN") { return left.role == "WAN" }
            return left.name < right.name
        }
        info.ports = ports

        // ---- 客户端 ----
        //
        // **只认 GL 自己的接口**（v2.8.1 按用户要求改）：名单、名称、IP、接入方式、
        // 实时速率、累计流量、在线状态全部来自 `ubus call gl-clients list`，
        // 别名与设备类型来自 `uci show gl-client`，拦截状态来自 `gl-black_white_list`。
        // 以前还抓 iwinfo 的关联表补信号、读 `/tmp/dhcp.leases` 补名称，两条都不要了：
        // iwinfo 是 LuCI 那一套，读出来的 MAC 与官方列表对不上（这台机器上随机 MAC
        // 一变，官方列表里是 9C:…:0D、关联表里是 9E:…:8D，信号就永远落到空处），
        // 租约同理——官方 `name` 本来就是从租约来的，再读一遍只是绕路。

        // ---- 黑名单：哪些设备被禁止上网 ----
        //
        // `gl-black_white_list` 就是 GL 官方 App 里那个「阻止入网」：内核模块读
        // `/proc/gl-black_white_list/control`，配置面是这一段的一个个 `list mac`。
        // 这里只当只读事实用——设备行上要能看出「这台已经被拦了」，
        // 否则改完看不出效果，用户会以为写操作没生效。
        var blocked: [String] = []
        for (key, value) in uciValues(sections["BLACK"] ?? "")
        where key.hasSuffix(".mac") && !value.isEmpty {
            blocked.append(value.uppercased())
        }
        info.blockedMACs = blocked

        // ---- 保留地址：`dhcp` 里每个 host 段是 mac + ip 一对 ----
        let dhcpConf = uciValues(sections["DHCPCFG"])
        var hostMAC: [String: String] = [:]
        for (key, value) in dhcpConf where key.hasSuffix(".mac") && key.contains("@host") {
            hostMAC[String(key.dropLast(".mac".count))] = value.uppercased()
        }
        var reserved: [String: String] = [:]
        for (prefix, mac) in hostMAC {
            if let ip = dhcpConf[prefix + ".ip"], !ip.isEmpty { reserved[mac] = ip }
        }
        info.reservedIPs = reserved

        // ---- 名字与设备类型：都从官方配置 `gl-client` 取 ----
        //
        // `alias` 是用户在官方 App 里改过的名字，`class` 是官方 App 给这台设备判的
        // 设备类型（phone / laptop / television…）。两者都按 MAC 存，比其他来源可靠。
        // 名称顺序：别名 → 官方列表的 `name` → IP。
        //
        // v3.3.2 起**不再做「同名就丢弃」**：那道光是为了防 v2.8.0 那次
        // 「4 个 MAC 一起报 Xiaomi-14」，但它会误伤真事——本机实测（2026-11-22）
        // 一台电脑两块网卡都叫 `Catmint`，于是两条记录都被降级成 IP，而网页后台
        // `#/clients` 照原样显示 `Catmint`，看上去就是「跟后台对不上」。
        // 后台读的是同一个 `gl-clients` 的 `name`（rpc 模块 `clients.get_list`），
        // 它不做任何唯一性判断；要跟后台一字不差，这里也只能照原样用。
        let glClient = uciValues(sections["GCONF"])
        var aliasByMAC: [String: String] = [:]
        var classByMAC: [String: String] = [:]
        for (key, value) in glClient where !value.isEmpty
        && (key.hasSuffix(".alias") || key.hasSuffix(".class")) {
            let prefix = String(key.dropLast(6))
            guard let mac = glClient[prefix + ".mac"], !mac.isEmpty else { continue }
            if key.hasSuffix(".alias") { aliasByMAC[mac.uppercased()] = value }
            if key.hasSuffix(".class") { classByMAC[mac.uppercased()] = value }
        }

        var raw: [(object: [String: Any], mac: String)] = []
        for rawLine in (sections["CLIENTS"] ?? "").split(separator: "\n") {
            let text = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("{"), let data = text.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            let mac = ((object["mac"] as? String) ?? "").uppercased()
            raw.append((object, mac))
        }

        var clients: [NetClient] = []
        for entry in raw {
            let object = entry.object
            var client = NetClient()
            client.mac = entry.mac
            client.ip = (object["ip"] as? String) ?? ""
            client.online = (object["online"] as? Bool) ?? false
            let rawIface = (object["iface"] as? String) ?? ""
            client.iface = clientIfaceName(rawIface)
            // 官方列表里还带着接入口名（`rai0` / `ra1` / `wlan3`）。频段计数用它，
            // 比上面那个粗标签准；旧固件没这个键就是空串。
            client.dev = (object["dev"] as? String) ?? ""
            // 这台固件（GL-MT3600BE 4.9.0）的 `gl-clients` 没有 `dev`，但 `iface`
            // 带上了网络：`2.4G_Iot` / `5G_Guest` / `cable_Iot` / `mld_Guest`。
            // 官方 `gl_clients_update` 里这套标签是写死的，后缀就是归属。
            client.netTag = clientNetTag(rawIface)
            client.totalRx = looseNumber(object["total_rx"]) ?? 0
            client.totalTx = looseNumber(object["total_tx"]) ?? 0
            client.rxSpeed = looseNumber(object["rx"]) ?? 0
            client.txSpeed = looseNumber(object["tx"]) ?? 0
            client.blocked = blocked.contains(client.mac)
            client.reservedIP = reserved[client.mac] ?? ""
            client.deviceClass = classByMAC[client.mac] ?? ""

            // 名字：别名 → 官方 `name` → IP（与网页后台 `#/clients` 同一套，不做去重）。
            if let alias = aliasByMAC[client.mac] {
                client.alias = alias
                client.name = alias
            } else {
                let reported = ((object["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if reported != "*", !reported.isEmpty {
                    client.name = reported
                }
            }
            clients.append(client)
        }
        clients.sort { left, right in
            if left.online != right.online { return left.online }
            return (left.totalRx + left.totalTx) > (right.totalRx + right.totalTx)
        }
        info.clients = clients

        // ---- 中继（官方通道）----
        //
        // 配置面 `uci show repeater`，状态面 `ubus call repeater status`，
        // 蜂窝面 `ubus call cellular.modem status`。**不碰 LuCI 那一套**。
        info.repeater = parseRepeater(config: sections["REPEATER"],
                                      status: sections["REPSTAT"],
                                      modem: sections["MODEM"],
                                      usb: sections["USB"])

        // ---- 无线 ----
        //
        // UCI 是配置面（有哪些 radio / SSID / 加密 / 开关），iwinfo 是实测面
        // （此刻落在哪个信道、多宽、发射功率）。**SSID 与开关一律以 UCI 为准**：
        // MTK 驱动下主 SSID 被 `disabled=1` 关掉时，iwinfo 只会给一个 `ESSID: unknown`，
        // 拿它上屏就成了截图里那行「unknown」。
        let wifi = uciValues(sections["WLCFG"])

        var vaps: [NetVap] = []
        for (key, value) in wifi where key.hasPrefix("wireless.") && key.hasSuffix(".device") {
            let section = String(key.dropFirst("wireless.".count).dropLast(".device".count))
            guard !section.isEmpty else { continue }
            let flag: (String) -> String = { wifi["wireless.\(section).\($0)"] ?? "" }
            var vap = NetVap()
            vap.section = section
            vap.radio = value
            vap.ssid = flag("ssid")
            vap.ifname = flag("ifname")
            vap.encryption = flag("encryption")
            vap.mode = flag("mode")
            vap.disabled = flag("disabled") == "1"
            vap.guest = flag("guest") == "1" || flag("iot") == "1" || flag("multi_ap") == "1"
            vap.network = flag("network")
            vap.backhaul = flag("multi_ap") == "1"
            vaps.append(vap)
        }

        // **Sub-1 GHz 不上屏**（用户 2026-11-16 22:53：「Sub-1 GHz 这个隐藏掉」）。
        //
        // 4.11.0 给 HaLow 外挂建了一条 `wifis1g0`（`band='s1g'`，SSID `GL-Dongle-…-S1G`），
        // 它 `network=lan`，会以第三行的形式混进「主网络」。用户不要它。
        // 这里按**频段**剔除，不按段名：`bandLabel` 已经把 `s1g` 认成 `S1G`，
        // 采集照旧（数据都在），只是不进分组、也不占频段位。以后要放出来，删掉这一段即可。
        vaps.removeAll { vap in
            bandLabel(wifi["wireless.\(vap.radio).band"] ?? "") == "S1G"
        }

        // 主 SSID 的接口：MTK 固定 ra0 / rai0 / rax0，优先按名字认；认不出来就取
        // 第一个「不是访客、不是中继」的 AP。访客 / IoT / MLO 全都挂在同一个 radio 上。
        func mainVap(radio: String, band: String) -> NetVap? {
            let members = vaps.filter { $0.radio == radio }
            let expected = defaultIfname(for: band)
            if let match = members.first(where: { $0.ifname == expected }) { return match }
            if let match = members.first(where: { !$0.guest && $0.mode != "sta" }) { return match }
            return members.first
        }

        // 每个网口此刻的关联台数（采集脚本里 `iw dev <if> station dump` 数的）。
        var staCounts: [String: Int] = [:]
        for raw in (sections["WLSTA"] ?? "").split(separator: "\n") {
            let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2,
                  let count = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { continue }
            staCounts[parts[0]] = count
        }

        var radios: [String] = []
        for key in wifi.keys where key.hasPrefix("wireless.") && key.hasSuffix(".band") {
            radios.append(String(key.dropFirst("wireless.".count).dropLast(".band".count)))
        }
        radios.sort()

        var bands: [WifiBandInfo] = []
        for radio in radios {
            let bandCode = bandLabel(wifi["wireless.\(radio).band"] ?? "")
            // 认不出频段的 radio 直接跳过，不要拿空标签凑一片叶子。
            // v3.1.0 之前这里会继续走：4.11.0 固件给 HaLow 外挂写 `band='s1g'`，
            // `bandLabel` 不认识就返回空串，于是频段名成了「无线」、排序还排在最前
            // （`"" < "2.4" < "5"`），拓扑 `prefix(2)` 取的是它和 2.4G，5G 那片叶子
            // 就此消失——用户截图里顶部只剩「无线 / 2.4 GHz」就是这么来的。
            //
            // `S1G`（HaLow）现在也跳过：用户 2026-11-16 要求把它隐藏，见上面 `vaps.removeAll`。
            guard !bandCode.isEmpty, bandCode != "S1G" else { continue }
            let radioOff = (wifi["wireless.\(radio).disabled"] ?? "0") == "1"
            let main = mainVap(radio: radio, band: bandCode)

            var band = WifiBandInfo()
            band.band = bandCode
            band.ifname = (main?.ifname.isEmpty == false) ? (main?.ifname ?? "") : defaultIfname(for: bandCode)
            band.ssid = main?.ssid ?? ""
            band.ssidOn = !(main?.disabled ?? false)
            band.encryption = main?.encryption ?? ""
            band.up = !radioOff && band.ssidOn
            band.channel = Int(wifi["wireless.\(radio).channel"] ?? "") ?? 0
            band.width = widthDigits(wifi["wireless.\(radio).htmode"] ?? "")
            // HaLow（`type='morse'`、`band='s1g'`）没有 `htmode`，带宽写在 `s1g_chanbw`
            // （`8` 就是 8 MHz）。不读这个字段，Sub-1 GHz 那行的频宽会一直是空的。
            if band.width.isEmpty {
                band.width = widthDigits(wifi["wireless.\(radio).s1g_chanbw"] ?? "")
            }
            // 写回配置要用的三样：段名、当前密码、是否隐藏。
            band.radio = radio
            band.section = main?.section ?? ""
            // 信道 / 频宽 / 功率都存在 radio 上（不是 VAP），写回时也写 radio。
            band.channelMode = wifi["wireless.\(radio).channel"] ?? ""
            band.htmode = wifi["wireless.\(radio).htmode"] ?? ""
            band.txPowerPercent = Int(wifi["wireless.\(radio).txpower"] ?? "") ?? 0
            if let sec = main?.section, !sec.isEmpty {
                band.key = wifi["wireless.\(sec).key"] ?? ""
                band.hidden = (wifi["wireless.\(sec).hidden"] ?? "0") == "1"
            }

            // 台数：**直接数这个网口的关联终端**（采集里 `iw dev <if> station dump`）。
            //
            // 不能按 `gl-clients` 的 `iface` 粗标签数：`clientIfaceName` 把
            // `2.4G_Iot` / `2.4G_Guest` 都归一成 `2.4G`，主网络于是把访客和 IoT 的
            // 设备一起算进来（用户 2026-11-28：「无线页数据显示有问题，IoT 接入设备有误」）。
            // 这台固件的 `gl-clients list` 里**根本没有 `dev` 这个键**，所以
            // 「先按 dev、再按标签」两条路都会落空。
            // 关联表是唯一按网口分得清的口径；读不到时才退回名单里的 `dev` / 网络标签。
            if let exact = staCounts[band.ifname] {
                band.clients = exact
            } else {
                band.clients = clients.filter { client in
                    guard client.online else { return false }
                    if !client.dev.isEmpty, !band.ifname.isEmpty { return client.dev == band.ifname }
                    guard client.netTag == "main" else { return false }
                    return !band.band.isEmpty && client.iface == "\(band.band)G"
                }.count
            }
            band.extraNets = vaps.filter {
                $0.radio == radio && $0.section != main?.section && !$0.disabled && $0.mode == "ap"
            }.count

            if let text = sections["AP \(band.ifname)"], !text.isEmpty {
                for rawLine in text.split(separator: "\n") {
                    let line = String(rawLine)
                    if let range = line.range(of: "Channel: ") {
                        let rest = String(line[range.upperBound...])
                        let head = rest.split(separator: " ").first.map(String.init) ?? ""
                        if let channel = Int(head) { band.channel = channel }
                    }
                    if let range = line.range(of: "HT Mode: ") {
                        // 只在 UCI 没写 `htmode` 时才用实测值：配置写的是 EHT40、
                        // 接口没起 beacon 时 iwinfo 会报默认的 HT20，拿它覆盖就把 40 说成 20 了。
                        let width = widthDigits(String(line[range.upperBound...]))
                        if band.width.isEmpty, !width.isEmpty { band.width = width }
                    }
                    if let range = line.range(of: "Tx-Power: ") {
                        let head = String(line[range.upperBound...]).split(separator: " ").first.map(String.init) ?? ""
                        if let power = Int(head) { band.txPower = power }
                    }
                }
            }
            bands.append(band)
        }
        bands.sort { $0.band < $1.band }
        info.bands = bands

        // ---- 无线四组（v3.0.0）----
        //
        // 主 / 访客 / IoT / 多链路各一张卡。分组线索全在 UCI 里：
        //   - `network=guest|iot` → 访客 / IoT（GL 固件就是这么分的，比 `guest=1` 那类选项可靠）；
        //   - `wireless.mld0.iface='ra2 rai2'` 里列到的网口 → 多链路；
        //   - 剩下 `network=lan` 的 AP → 主网络（一个 radio 一条）。
        let wifiNetcfg = uciValues(sections["NETCFG"])
        let mldIfaces = (wifi["wireless.mld0.iface"] ?? "")
            .split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty }
        let mloSupported = !mldIfaces.isEmpty || wifi["wireless.mld0.disabled"] != nil


        /// 把一条 `wifi-iface` 摊成编辑页要用的那一套字段（和主网络同构）。
        func memberInfo(_ vap: NetVap) -> WifiBandInfo {
            var item = WifiBandInfo()
            item.band = bandLabel(wifi["wireless.\(vap.radio).band"] ?? "")
            item.ifname = vap.ifname
            item.section = vap.section
            item.radio = vap.radio
            item.ssid = vap.ssid
            item.ssidOn = !vap.disabled
            item.encryption = vap.encryption
            item.key = wifi["wireless.\(vap.section).key"] ?? ""
            item.hidden = (wifi["wireless.\(vap.section).hidden"] ?? "0") == "1"
            item.clients = staCounts[vap.ifname] ?? 0
            item.channelMode = wifi["wireless.\(vap.radio).channel"] ?? ""
            item.htmode = wifi["wireless.\(vap.radio).htmode"] ?? ""
            item.txPowerPercent = Int(wifi["wireless.\(vap.radio).txpower"] ?? "") ?? 0
            // 随机 BSSID 是**每个 wifi-iface 自己**的一项（官方「启用随机化的 BSSID」）。
            // 读不到时按开算：GL 出厂默认就是开的。
            item.randomBSSID = (wifi["wireless.\(vap.section).random_bssid"] ?? "1") != "0"
            // 「已初始化」= `init=1` 或它本身在广播。官方用 `m["init"] == "1" || ssidOn`，
            // 用来区分「固件预置的模板段」和「用户真的建过这个网络」。
            item.initialized = (wifi["wireless.\(vap.section).init"] ?? "0") == "1" || item.ssidOn
            item.dfsEnabled = (wifi["wireless.\(vap.radio).dfs_enable"] ?? "0") == "1"
            let radioOff = (wifi["wireless.\(vap.radio).disabled"] ?? "0") == "1"
            item.radioOff = radioOff
            item.up = !radioOff && item.ssidOn
            return item
        }

        func makeGroup(_ kind: WifiNetGroup.Kind, _ source: [NetVap]) -> WifiNetGroup? {
            let apVaps = source.filter { $0.mode == "ap" }
            guard !apVaps.isEmpty else { return nil }
            var group = WifiNetGroup()
            group.kind = kind
            group.members = apVaps.map { memberInfo($0) }.sorted { $0.band < $1.band }
            group.ssid = apVaps.first?.ssid ?? ""
            group.key = group.members.first?.key ?? ""
            group.hidden = group.members.first?.hidden ?? false
            group.broadcasting = group.members.contains { $0.ssidOn }
            group.clients = group.members.reduce(0) { $0 + $1.clients }
            let net = kind.networkName
            if !net.isEmpty {
                group.networkOn = (wifiNetcfg["network.\(net).disabled"] ?? "0") != "1"
            }
            group.editable = group.members.allSatisfy { $0.editable }
            return group
        }

        var groups: [WifiNetGroup] = []
        // 多链路先挑：它的成员也是 `network=lan`，不先剔出去就会被算进主网络。
        if mloSupported {
            if let group = makeGroup(.mlo, vaps.filter { mldIfaces.contains($0.ifname) }) {
                groups.append(group)
            }
        }
        let claimed = Set(mldIfaces)
        let mainVaps = vaps.filter {
            $0.mode == "ap" && !claimed.contains($0.ifname)
                && $0.network != "guest" && $0.network != "iot"
                // 回程 BSS（`multi_ap=1`）不是给人连的网络，剔掉。
                && !$0.backhaul
        }
        if let group = makeGroup(.main, mainVaps) { groups.append(group) }
        if let group = makeGroup(.guest, vaps.filter { $0.network == "guest" }) { groups.append(group) }
        if let group = makeGroup(.iot, vaps.filter { $0.network == "iot" }) { groups.append(group) }

        // 访客 / IoT 一条都没建时也留一张空卡（里面放「添加网络」），否则用户没入口。
        for kind in [WifiNetGroup.Kind.guest, .iot] where !groups.contains(where: { $0.kind == kind }) {
            var empty = WifiNetGroup()
            empty.kind = kind
            empty.editable = false
            let net = kind.networkName
            empty.networkOn = (wifiNetcfg["network.\(net).disabled"] ?? "0") != "1"
            groups.append(empty)
        }

        // 固定顺序：主网络 → 访客 → IoT → 多链路。
        let kindOrder: [WifiNetGroup.Kind] = [.main, .guest, .iot, .mlo]
        groups.sort {
            (kindOrder.firstIndex(of: $0.kind) ?? 9) < (kindOrder.firstIndex(of: $1.kind) ?? 9)
        }
        info.wifiGroups = groups
        info.mloSupported = mloSupported

        if info != network { network = info }
    }

    /// `gl-clients` 的 `iface`：`5G` / `2.4G` / `cable`。换成界面上的说法。
    private func clientIfaceName(_ raw: String) -> String {
        let value = raw.lowercased()
        if value.contains("cable") || value.contains("eth") { return "有线" }
        // HaLow 的接入标签官方给的是 `S1G` / `s1g`（4.11.0 起有这支外挂）。
        if value == "s1g" || value.contains("s1g") { return "S1G" }
        if value.hasPrefix("6") { return "6G" }
        if value.hasPrefix("2") { return "2.4G" }
        if value.hasPrefix("5") { return "5G" }
        return raw
    }

    /// `gl-clients` 的 `iface` 后缀就是设备归属的网络。
    ///
    /// 官方脚本 `/usr/bin/gl_clients_update` 里的取值是写死的一串：
    /// `2.4G_Guest` / `5G_Guest` / `6G_Guest` / `mld_Guest` / `cable_Guest`、
    /// `2.4G_Iot` / `5G_Iot` / `cable_Iot`、`cable_Vlan`，不带后缀的是主网络。
    /// 分不出归属时按主网络算（宁可少算别人的，也不要把访客算进主网）。
    private func clientNetTag(_ raw: String) -> String {
        let value = raw.lowercased()
        if value.contains("_iot") { return "iot" }
        if value.contains("_guest") { return "guest" }
        if value.contains("_vlan") { return "vlan" }
        if value.hasPrefix("mld") { return "mlo" }
        return "main"
    }

    /// `gl-clients` 的数字有时是字符串（`total_rx`），有时是数字（`rx`）。
    private func looseNumber(_ any: Any?) -> Double? {
        if let value = any as? NSNumber { return value.doubleValue }
        if let value = any as? String { return Double(value) }
        return nil
    }

    // MARK: - 网络页的写操作
    //
    // 这一页原来只读，用户 2026-11-15 要求「要能修改」。能改的四件事都写路由器
    // 自己的配置，和 GL 官方 App 同一套（不是自己发明的通道）：
    //   - 无线：`uci set wireless.<段>.*` + `wifi reload`，只 reload 配置，不重启机器；
    //   - 设备改名：`uci set gl-client.<段>.alias`——官方客户端列表显示的就是 alias；
    //   - 阻止入网：`gl-black_white_list` 的 `list mac` + 重启那支服务（内核模块读 /proc）；
    //   - 出口重连：中继先 `repeater reload`，再 `ifdown/ifup <wan|wwan>`。
    //
    // 每个写操作都会**回读**：写进去不算成功，`uci get` 读回来对得上才算。
    // 之前吃过「界面报成功、路由器没动」的亏（段名写错时 uci 只打一行 warning）。

    /// 改局域网 DHCP 地址池与租期（v2.9.0，局域网与端口二级页）。返回 `nil` 表示成功。
    ///
    /// **只动 `dhcp.lan` 的 `start` / `limit` / `leasetime` 三个字段，不碰 LAN IP**：
    /// 改局域网地址等于换掉这条 SSH 的对端，保存成功的下一帧就再也连不上，
    /// 那不是一次「保存」应该承担的操作（官方 App 也是改完要求重新登录）。
    ///
    /// 池子大小由 `limit` 表示，所以传进来的「结束地址」在这里换算成 `end - start + 1`。
    func saveLanDHCP(start: Int, end: Int, lease: String) async -> String? {
        let limit = max(end - start + 1, 1)
        var lines: [String] = []
        lines.append("uci -q set dhcp.lan.start=\(shQuote(String(start)))")
        lines.append("uci -q set dhcp.lan.limit=\(shQuote(String(limit)))")
        lines.append("uci -q set dhcp.lan.leasetime=\(shQuote(lease))")
        lines.append("uci -q commit dhcp")
        // dnsmasq 读的是配置，不重启这支服务新池子不生效（和黑名单那支同一个道理）。
        lines.append("/etc/init.d/dnsmasq restart >/dev/null 2>&1")
        lines.append("echo @@LANRB")
        lines.append("uci -q get dhcp.lan.start; uci -q get dhcp.lan.limit; uci -q get dhcp.lan.leasetime")
        do {
            let output = try await execute(lines.joined(separator: "; "), timeout: 30)
            let body = output.components(separatedBy: "@@LANRB").last ?? ""
            let values = body.split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard values.count >= 3 else { return "路由器没有回读配置，请稍后再试" }
            guard values[0] == String(start),
                  values[1] == String(limit),
                  values[2] == lease else {
                return "写入未生效（回读 \(values.joined(separator: " / "))）"
            }
            return nil
        } catch {
            return "写入失败：\(error.localizedDescription)"
        }
    }

    /// 改一个频段的 Wi-Fi。返回 `nil` 表示成功，否则是要显示给用户的错误文案。
    ///
    /// `channel` / `width` / `power` 传 `nil` 表示「这一项不动」：
    /// 列表里那个开关只想切开关时，不该顺手把信道从「自动」写死成当前实测值。
    @discardableResult
    func saveBand(_ band: WifiBandInfo, ssid: String, key: String,
                  hidden: Bool, enabled: Bool,
                  channel: String? = nil, width: String? = nil,
                  power: Int? = nil,
                  encryption: String? = nil, randomBSSID: Bool? = nil) async -> String? {
        guard connected else { return "还没连上路由器" }
        guard band.editable else { return "读不到这个频段的配置段名，改不了" }

        // 关掉「手机自己正在连的那一路」是单行道：一关手机就掉出 Wi-Fi，App 再也连不回去
        // 把它打开，只能换别的信号或上网页后台。这里直接拦下来，把该先做的事说清楚。
        if !enabled, !band.ifname.isEmpty, await linkInterfaceName() == band.ifname {
            let name = band.band.isEmpty ? "当前" : "\(band.band) GHz "
            return "这一路正是手机当前连接的那路无线（\(name)）：关掉后 App 会立刻失联，也没法再把它打开。请先把手机连到其它频段，再回来关它"
        }

        let name = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Wi-Fi 名称不能为空" }
        if name.count > 32 { return "Wi-Fi 名称不能超过 32 个字符" }

        // 有密码的那种加密（psk2 / sae-mixed …）才管密码；`none` 时不动 `key`。
        //
        // 这里必须看「这次要写下去的」（`encryption`），不能只看旧的 `band.encryption`：
        // 在表单里从 WPA2 切到「无密码」时，旧值仍是 psk2，会拿空密码去撞 8–63 位校验，
        // 用户看到的是「密码要 8–63 个字符」，永远存不成无密码。
        let finalEncryption = encryption ?? band.encryption
        let needsKey = !finalEncryption.isEmpty && finalEncryption != "none"
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyChanged = needsKey && secret != band.key
        if keyChanged, secret.count < 8 || secret.count > 63 {
            return "密码要 8–63 个字符"
        }

        var lines: [String] = []
        lines.append("uci -q set wireless.\(band.section).ssid=\(shQuote(name))")
        if keyChanged { lines.append("uci -q set wireless.\(band.section).key=\(shQuote(secret))") }
        lines.append("uci -q set wireless.\(band.section).hidden='\(hidden ? "1" : "0")'")
        if let encryption {
            lines.append("uci -q set wireless.\(band.section).encryption=\(shQuote(encryption))")
            // 换成「无密码」时留着旧 key，hostapd 仍按 WPA 起（有些固件会直接不起），
            // 设备也搜到一个「有锁」的网络却连不上。
            if encryption == "none" {
                lines.append("uci -q delete wireless.\(band.section).key 2>/dev/null; true")
            }
        }
        if let randomBSSID {
            lines.append("uci -q set wireless.\(band.section).random_bssid='\(randomBSSID ? "1" : "0")'")
        }
        lines.append("uci -q set wireless.\(band.section).disabled='\(enabled ? "0" : "1")'")
        if enabled {
            lines.append("uci -q set wireless.\(band.section).init='1'")
        }
        // 打开时顺手把整个 radio 也拉起来：这台机器出现过「主 SSID 开着、radio 被关」
        // 的状态，只改 VAP 的话开关看着亮了、信号还是没有。
        if enabled, !band.radio.isEmpty {
            lines.append("uci -q set wireless.\(band.radio).disabled='0'")
        }

        // ---- 信道 / 频宽 / 发射功率：三项都在 radio 段上 ----
        if let channel, !band.radio.isEmpty {
            lines.append("uci -q set wireless.\(band.radio).channel=\(shQuote(channel))")
        }
        if let width, !band.radio.isEmpty {
            // `htmode` 的前缀是制式（EHT / HE / VHT），不能只写数字——
            // 这里沿用当前值的前缀，读不到就按这台机器的 EHT 写。
            let prefix = htmodePrefix(band.htmode)
            lines.append("uci -q set wireless.\(band.radio).htmode=\(shQuote(prefix + width))")
        }
        if let power, !band.radio.isEmpty {
            lines.append("uci -q set wireless.\(band.radio).txpower=\(shQuote(String(power)))")
        }
        lines.append("uci -q commit wireless")
        // 回读：名称、隐藏、开关；改过的信道 / 频宽 / 功率也各读一遍。
        lines.append("echo @@SSID; uci -q get wireless.\(band.section).ssid")
        lines.append("echo @@HIDDEN; uci -q get wireless.\(band.section).hidden")
        lines.append("echo @@OFF; uci -q get wireless.\(band.section).disabled")
        lines.append("echo @@ENC; uci -q get wireless.\(band.section).encryption")
        lines.append("echo @@RBSS; uci -q get wireless.\(band.section).random_bssid")
        if !band.radio.isEmpty {
            lines.append("echo @@CH; uci -q get wireless.\(band.radio).channel")
            lines.append("echo @@HT; uci -q get wireless.\(band.radio).htmode")
            lines.append("echo @@TP; uci -q get wireless.\(band.radio).txpower")
        }
        // 生效：`wifi reload` 单独发，不在这条命令里。
        // 以前这里写着「只按新配置重建无线，不动系统时钟、不断 SSH」——**断不断 SSH
        // 跟时钟没关系**：手机连的就是这台路由器，reload 一跑连接就断，后面的
        // `@@DONE ok` 收不到，于是误判成「没写进去」。见 `reloadWireless`。
        lines.append("echo @@DONE ok")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 60))
            guard (sections["DONE"] ?? "").contains("ok") else { return "路由器没有回应，配置可能没写进去" }
            let readBack = (sections["SSID"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard readBack == name else { return "名称没写进去（读回来是「\(readBack)」）" }
            let hiddenBack = (sections["HIDDEN"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard hiddenBack == (hidden ? "1" : "0") else { return "隐藏开关没写进去" }
            let offBack = (sections["OFF"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard offBack == (enabled ? "0" : "1") else { return "启用开关没写进去" }
            if let encryption {
                let back = (sections["ENC"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard back == encryption else { return "安全性没写进去（读回来是「\(back)」）" }
            }
            if let randomBSSID {
                let back = (sections["RBSS"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let want = randomBSSID ? "1" : "0"
                // 旧固件本来就没有这一项、写进去也不会回显时，别把保存判成失败。
                guard back.isEmpty || back == want else { return "随机 BSSID 没写进去" }
            }
            if let channel {
                let back = (sections["CH"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard back == channel else { return "信道没写进去（读回来是「\(back)」）" }
            }
            if let width {
                let back = (sections["HT"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard back == htmodePrefix(band.htmode) + width else {
                    return "频宽没写进去（读回来是「\(back)」）"
                }
            }
            if let power {
                let back = (sections["TP"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard back == String(power) else { return "发射功率没写进去（读回来是「\(back)」）" }
            }
            await reloadWireless()
            return nil
        } catch {
            return describe(error)
        }
    }

    /// `EHT40` → `EHT`。取不到就按这台机器的制式写 `EHT`。
    private func htmodePrefix(_ raw: String) -> String {
        let letters = raw.prefix { $0.isLetter }
        return letters.isEmpty ? "EHT" : String(letters).uppercased()
    }

    // MARK: - 无线四组（写）
    //
    // 主 / 访客 / IoT / 多链路这一层是 v3.0.0 新加的。写的时候有三处要同时动，
    // 少一个就会出现「界面开着、手机搜不到」：
    //   1. 每个频段那条 `wifi-iface` 的 `disabled`；
    //   2. 打开时把所在 radio 也拉起来（这台机器出现过 SSID 开着、radio 被关的状态）；
    //   3. 访客 / IoT 还有独立的 `network.guest|iot`（关了就没有 DHCP），
    //      多链路还有聚合段 `wireless.mld0`（它的 ssid / key 要和成员一致）。

    /// 开 / 关一整组网络。返回 `nil` 表示成功。
    @discardableResult
    func setWifiGroup(_ group: WifiNetGroup, on: Bool) async -> String? {
        guard connected else { return "还没连上路由器" }
        guard group.editable, !group.members.isEmpty else { return "这组网络还没建，先添加再说" }

        let off = on ? "0" : "1"
        var lines: [String] = []
        for member in group.members where !member.section.isEmpty {
            lines.append("uci -q set wireless.\(member.section).disabled='\(off)'")
            // `init='1'` 是 GL 固件给 VAP 打的「该初始化」标记。少了它，
            // 某些固件 reload 之后只会把配置改掉、不重建这个 VAP——
            // 界面上开着，手机却搜不到（官方 App 的开关也一直在写这一项）。
            lines.append("uci -q set wireless.\(member.section).init='1'")
            if on, !member.radio.isEmpty {
                lines.append("uci -q set wireless.\(member.radio).disabled='0'")
            }
        }
        if group.kind == .mlo {
            lines.append("uci -q set wireless.mld0.disabled='\(off)'")
            // GL 自己那份状态也一起改：官方 `get_mlo_config` 读的是 `/etc/config/mlo`，
            // 只改 `wireless.mld0` 会让页面和运行态对不上（见 createWifiGroup 的取证表）。
            lines.append("[ -f /etc/config/mlo ] && uci -q set mlo.mld0.disabled='\(off)'")
            lines.append("[ -f /etc/config/mlo ] && uci -q commit mlo")
        }
        let net = group.kind.networkName
        if !net.isEmpty {
            lines.append("uci -q set network.\(net).disabled='\(off)'")
        }
        lines.append("uci -q commit wireless")
        if !net.isEmpty { lines.append("uci -q commit network") }

        // 桥接先起：`ifup guest` 会建 `br-guest`，hostapd 重启时才有地方挂 VAP。
        // 顺序很重要——放在 `wifi reload` 之后的话，VAP 起来时桥还不存在。
        if !net.isEmpty {
            lines.append("\(on ? "ifup" : "ifdown") \(net) >/dev/null 2>&1")
        }

        // 回读：每条成员的 disabled、mld0、独立 network 段都要对上。
        var expect: [(String, String)] = []
        for member in group.members where !member.section.isEmpty {
            expect.append((member.section, off))
            lines.append("echo \"@@RB \(member.section) $(uci -q get wireless.\(member.section).disabled)\"")
        }
        if group.kind == .mlo {
            expect.append(("mld0", off))
            lines.append("echo \"@@RB mld0 $(uci -q get wireless.mld0.disabled)\"")
            expect.append(("mlo.mld0", off))
            lines.append("[ -f /etc/config/mlo ] && echo \"@@RB mlo.mld0 $(uci -q get mlo.mld0.disabled)\"")
        }
        if !net.isEmpty {
            expect.append((net, off))
            lines.append("echo \"@@RB \(net) $(uci -q get network.\(net).disabled)\"")
        }
        lines.append("echo @@DONE ok")

        do {
            let text = try await execute(lines.joined(separator: "; "), timeout: 90)
            guard text.contains("@@DONE ok") else { return "路由器没有回应，配置可能没写进去" }
            var readBack: [String: String] = [:]
            for raw in text.split(separator: "\n") {
                let parts = raw.split(separator: " ").map(String.init)
                guard parts.count >= 3, parts[0] == "@@RB" else { continue }
                readBack[parts[1]] = parts[2].trimmingCharacters(in: .whitespaces)
            }
            for (name, want) in expect {
                // `mlo.mld0` 只在带 `/etc/config/mlo` 的固件上才有，读不到不算失败。
                if name == "mlo.mld0", readBack[name] == nil { continue }
                guard readBack[name] == want else {
                    let got = readBack[name] ?? "空"
                    return "「\(name)」没写进去（读回来是「\(got)」）"
                }
            }
            // 配置已经确认写进去了，最后才重启无线（这一步会断线，见 reloadWireless）
            await reloadWireless()
            // 界面自己 refresh（saveBand 的做法一致），这里不重复采一轮
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 移除一整组附加网络（访客 / IoT / 多链路）。返回 `nil` 表示成功。
    ///
    /// **不 `uci delete`**：这几条 `wifi-iface` 是固件预置的模板段，段名（`ra1` / `rai1`）
    /// 和 MTK 的 vifidx 绑在一起；真删掉再创建会把索引搞乱，那个频段直接起不来。
    /// 官方 App 的「移除」也是同一套：`disabled=1` + `init=0`，配置留着但不再启用，
    /// 界面回到「未创建」，下次「添加」就是把同一批段重新初始化。
    @discardableResult
    func deleteWifiGroup(_ group: WifiNetGroup) async -> String? {
        guard connected else { return "还没连上路由器" }
        guard group.kind != .main else { return "主网络不能移除" }
        guard !group.members.isEmpty else { return "这组网络还没建，没有可移除的配置" }

        var lines: [String] = []
        for member in group.members where !member.section.isEmpty {
            lines.append("uci -q set wireless.\(member.section).disabled='1'")
            lines.append("uci -q set wireless.\(member.section).init='0'")
        }
        if group.kind == .mlo {
            lines.append("uci -q set wireless.mld0.disabled='1'")
            // `/etc/config/mlo` 里那份也要标成停用，否则重启后 GL 的脚本会按旧状态处理。
            lines.append("[ -f /etc/config/mlo ] && uci -q set mlo.mld0.disabled='1'")
            lines.append("[ -f /etc/config/mlo ] && uci -q commit mlo")
        }
        let net = group.kind.networkName
        if !net.isEmpty {
            lines.append("uci -q set network.\(net).disabled='1'")
            lines.append("uci -q commit network")
        }
        lines.append("uci -q commit wireless")
        // 桥接先撤，免得 hostapd 重启时还有 VAP 往 br-guest / br-iot 上挂。
        if !net.isEmpty {
            lines.append("ifdown \(net) >/dev/null 2>&1")
        }

        var expect: [(String, String)] = []
        for member in group.members where !member.section.isEmpty {
            expect.append((member.section, "1"))
            lines.append("echo \"@@RB \(member.section) $(uci -q get wireless.\(member.section).disabled)\"")
        }
        if group.kind == .mlo {
            expect.append(("mld0", "1"))
            lines.append("echo \"@@RB mld0 $(uci -q get wireless.mld0.disabled)\"")
            expect.append(("mlo.mld0", "1"))
            lines.append("[ -f /etc/config/mlo ] && echo \"@@RB mlo.mld0 $(uci -q get mlo.mld0.disabled)\"")
        }
        if !net.isEmpty {
            expect.append((net, "1"))
            lines.append("echo \"@@RB \(net) $(uci -q get network.\(net).disabled)\"")
        }
        lines.append("echo @@DONE ok")

        do {
            let text = try await execute(lines.joined(separator: "; "), timeout: 60)
            guard text.contains("@@DONE ok") else { return "路由器没有回应，配置可能没写进去" }
            var readBack: [String: String] = [:]
            for raw in text.split(separator: "\n") {
                let parts = raw.split(separator: " ").map(String.init)
                guard parts.count >= 3, parts[0] == "@@RB" else { continue }
                readBack[parts[1]] = parts[2].trimmingCharacters(in: .whitespaces)
            }
            for (name, want) in expect {
                if name == "mlo.mld0", readBack[name] == nil { continue }
                guard readBack[name] == want else {
                    let got = readBack[name] ?? "空"
                    return "「\(name)」没停用（读回来是「\(got)」）"
                }
            }
            await reloadWireless()
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 重启无线，让刚写的配置真正生效。
    ///
    /// **这一步一定会把 App 自己的连接掐断**：手机连的就是这台路由器的 Wi-Fi，
    /// `wifi reload` 会把所有 AP 停掉再拉起来（实测 3~6 秒）。
    ///
    /// v3.0.9 之前 `wifi reload`、回读、`@@DONE ok` 串在同一条命令里，于是：
    /// reload 一执行连接就断，后半段回读和 DONE 全收不到 → `text` 里没有 `@@DONE` →
    /// 判成「路由器没有回应，配置可能没写进去」→ 开关弹回原位。
    /// 用户看到的就是「开关不生效」（2026-11-16 03:30 三个开关全中）。
    /// 实际上配置早就写进去了——**这就是修之前的真 bug**。
    ///
    /// 所以现在：写配置与重启分成两条命令，前一条只做 UCI 并回读（不会断线），
    /// 这一条**不等结果**（`try?`），断线是预期现象；随后主动丢掉旧会话、
    /// 等 AP 起来再重连，否则之后每一拍采集都会拿死会话报错。
    private func reloadWireless() async {
        // 断线这几秒里别让轮询拿死会话去撞：先停掉，reconnect 成功后它会自己重开。
        pollTask?.cancel()
        pollTask = nil
        _ = try? await execute("wifi reload >/dev/null 2>&1", timeout: 20)
        // 旧会话已经随无线一起没了，显式丢掉，让下一步的 connect 从干净状态开始。
        ssh.disconnect()
        // 8 秒 = AP 自己回来（3~6 秒）+ iOS 重新连上 Wi-Fi（2~4 秒）。宁可多等一秒，
        // 也别在 AP 还没起来的时候去连——那会直接弹一个「连接中断」的红字。
        // 但只连一次太脆：手机重新关联 Wi-Fi 的耗时 6~30 秒都有，关掉某个频段、或者上级
        // AP 正在换信道时更久。所以是退避重试（合计约 50 秒）。改之前这里是「等 8 秒、连一次」，
        // 失败之后就掉进 `pollTick` 的「失败→重连→再失败」死循环，界面永远在转圈
        // 「正在恢复连接」（2026-11-17 用户截图：关掉一个无线后一直重连）。
        let steps: [Double] = [8, 8, 12, 12, 10]
        for step in steps {
            try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
            if await reconnect(force: true) { return }
            // `reconnect` 失败时会把轮询接回来（它默认「会话可能还活着」）。
            // 这会儿无线还没回来，让轮询对着死会话跑，只会再触发一轮重连，先按住。
            pausePolling()
        }
        // 全部失败：手机基本已经不在路由器的 Wi-Fi 上了（比如刚把手机正连的那路关掉）。
        // 停掉自动重连，并把唯一的出路写清楚——继续转圈只会让人以为 App 卡死了。
        autoReconnectPaused = true
        reconnecting = false
        status = "连接中断"
        presentError("已与路由器断开：手机可能已经掉出 Wi-Fi。请先在系统设置里连回路由器的其它信号，再回这里点右上角刷新。",
                     seconds: 20)
    }

    /// 手机这一条 SSH 连接是从哪个无线接口进来的（`ra0` / `rai0`…；走有线时空串）。
    ///
    /// 关掉手机正在连的那一路无线 = App 立刻失联，**而且再也连不回来把它打开**——
    /// 2026-11-17 用户就是把 2.4 GHz 关掉，手机掉出 Wi-Fi，App 一直转圈重连。
    /// 判据全是读回来的数据：`$SSH_CLIENT` 给客户端 IP，`/proc/net/arp` 换成 MAC，
    /// 再到各无线接口的关联表里找。**按接口比而不是按频段比**：手机连在访客 SSID 上时，
    /// 关掉同频段的主 SSID 并不影响它，按频段比会误拦。
    func linkInterfaceName() async -> String {
        guard let text = try? await execute(linkBandCommand, timeout: 12) else { return "" }
        for line in text.split(separator: "\n") where line.hasPrefix("LINK ") {
            let parts = line.split(separator: " ")
            guard parts.count >= 2 else { continue }
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty, value != "?" { return value }
        }
        return ""
    }

    var linkBandCommand: String {
        lowPriority("""
        CL=$(echo "$SSH_CLIENT" | awk '{print $1}')
        [ -n "$CL" ] || CL=$(echo "$SSH_CONNECTION" | awk '{print $1}')
        [ -n "$CL" ] || exit 0
        MAC=$(awk -v ip="$CL" '$1==ip{print $4}' /proc/net/arp 2>/dev/null | head -n 1)
        case "$MAC" in ""|00:00:00:00:00:00) exit 0;; esac
        for f in $(iwinfo 2>/dev/null | awk '/ESSID:/{print $1}'); do
          iwinfo "$f" assoclist 2>/dev/null | grep -qi "$MAC" || continue
          GH=$(iwinfo "$f" info 2>/dev/null | grep -o "[0-9][0-9]*[.][0-9][0-9]* GHz" | head -n 1 | awk '{print $1}')
          case "$GH" in
            2.*) echo "LINK $f 2.4";;
            6.*) echo "LINK $f 6";;
            5.*) echo "LINK $f 5";;
            *) case "$f" in
                 rai*) echo "LINK $f 5";;
                 rax*) echo "LINK $f 6";;
                 ra*) echo "LINK $f 2.4";;
                 *) echo "LINK $f ?";;
               esac;;
          esac
          exit 0
        done
        true
        """)
    }

    /// 改一组网络的名称 / 密码 / 隐藏。返回 `nil` 表示成功。
    ///
    /// 同一组的 2.4G 与 5G 是两条独立配置，名称和密码必须写成一样，
    /// 否则手机在两个频段上会看到两个不同名字的网络。
    @discardableResult
    func saveWifiGroup(_ group: WifiNetGroup, ssid: String, key: String,
                       hidden: Bool,
                       encryption: String? = nil,
                       randomBSSID: Bool? = nil,
                       bandOn: [String: Bool]? = nil) async -> String? {
        guard connected else { return "还没连上路由器" }
        guard group.editable, !group.members.isEmpty else { return "这组网络还没建" }

        let name = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Wi-Fi 名称不能为空" }
        if name.count > 32 { return "Wi-Fi 名称不能超过 32 个字符" }

        // 选了「无密码」就不校验密码；其余档位要 8–63 位。
        let finalEncryption = encryption ?? group.members.first?.encryption ?? ""
        let needsKey = !finalEncryption.isEmpty && finalEncryption != "none"
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyChanged = needsKey && secret != group.key
        if keyChanged, secret.count < 8 || secret.count > 63 { return "密码要 8–63 个字符" }

        // 频段开关：全关 = 这一组下线（连 `network.guest|iot` 一起关，否则桥还在）。
        let anyOn = bandOn.map { map in group.members.contains { map[$0.band] ?? false } }
        // 多链路少了两段就聚不起来，固件会直接拒绝——先在这里拦住，别等写进去再报错。
        if group.kind == .mlo, let bandOn,
           group.members.filter({ bandOn[$0.band] ?? false }).count < 2 {
            return "多链路至少要留两个频段才能聚合；要停用请直接关这一组"
        }

        // 关掉「手机自己正在连的那一路」是单行道：一关就掉出 Wi-Fi，App 再也连不回来
        // 把它打开（与 `saveBand` 同一条规矩）。按成员逐个拦，说清是哪一路。
        if let bandOn {
            let current = await linkInterfaceName()
            for member in group.members where !(bandOn[member.band] ?? false) {
                guard !member.ifname.isEmpty, member.ifname == current else { continue }
                let bandText = member.band.isEmpty ? "当前" : "\(member.band) GHz "
                return "这一路正是手机当前连接的那路无线（\(bandText)）：关掉后 App 会立刻失联，"
                    + "也没法再把它打开。请先把手机连到其它频段，再回来关它"
            }
        }

        var lines: [String] = []
        for member in group.members where !member.section.isEmpty {
            lines.append("uci -q set wireless.\(member.section).ssid=\(shQuote(name))")
            if keyChanged {
                lines.append("uci -q set wireless.\(member.section).key=\(shQuote(secret))")
            }
            lines.append("uci -q set wireless.\(member.section).hidden='\(hidden ? "1" : "0")'")
            if let encryption {
                lines.append("uci -q set wireless.\(member.section).encryption=\(shQuote(encryption))")
            }
            if let randomBSSID {
                lines.append("uci -q set wireless.\(member.section).random_bssid='\(randomBSSID ? "1" : "0")'")
            }
            if let bandOn {
                let on = bandOn[member.band] ?? false
                lines.append("uci -q set wireless.\(member.section).disabled='\(on ? "0" : "1")'")
                if on { lines.append("uci -q set wireless.\(member.section).init='1'") }
                // 打开某个频段时顺手把整个 radio 也拉起来（这台机器出现过 radio 被关、
                // SSID 配置还开着的情况；只改 VAP 的话开关亮了、信号还是没有）。
                if on, !member.radio.isEmpty {
                    lines.append("uci -q set wireless.\(member.radio).disabled='0'")
                }
            }
        }
        if group.kind == .mlo {
            lines.append("uci -q set wireless.mld0.ssid=\(shQuote(name))")
            if keyChanged {
                lines.append("uci -q set wireless.mld0.key=\(shQuote(secret))")
            }
            lines.append("uci -q set wireless.mld0.hidden='\(hidden ? "1" : "0")'")
            if let encryption {
                lines.append("uci -q set wireless.mld0.encryption=\(shQuote(encryption))")
            }
            if let anyOn {
                let off = anyOn ? "0" : "1"
                lines.append("uci -q set wireless.mld0.disabled='\(off)'")
                lines.append("[ -f /etc/config/mlo ] && uci -q set mlo.mld0.disabled='\(off)'")
                lines.append("[ -f /etc/config/mlo ] && uci -q commit mlo")
            }
        }
        let net = group.kind.networkName
        if !net.isEmpty, let anyOn {
            lines.append("uci -q set network.\(net).disabled='\(anyOn ? "0" : "1")'")
        }
        lines.append("uci -q commit wireless")
        if !net.isEmpty, bandOn != nil { lines.append("uci -q commit network") }
        // 桥接先起，hostapd 重启时才有地方挂 VAP（与 setWifiGroup 同一条顺序规矩）。
        if !net.isEmpty, let anyOn {
            lines.append("\(anyOn ? "ifup" : "ifdown") \(net) >/dev/null 2>&1")
        }

        // ---- 回读：改过的每一项都读一遍，读回来对得上才算成功 ----
        // 标签 → UCI 键；回读行统一是 `@@标签 段名 值`。
        var checks: [(tag: String, key: String, section: String, want: String)] = []
        for member in group.members where !member.section.isEmpty {
            checks.append(("SSID", "ssid", member.section, name))
            checks.append(("HIDE", "hidden", member.section, hidden ? "1" : "0"))
            if let encryption {
                checks.append(("ENC", "encryption", member.section, encryption))
            }
            if let randomBSSID {
                checks.append(("RBSS", "random_bssid", member.section, randomBSSID ? "1" : "0"))
            }
            if let bandOn {
                checks.append(("OFF", "disabled", member.section,
                               (bandOn[member.band] ?? false) ? "0" : "1"))
            }
        }
        for check in checks {
            lines.append("echo \"@@\(check.tag) \(check.section) $(uci -q get wireless.\(check.section).\(check.key))\"")
        }
        lines.append("echo @@DONE ok")

        do {
            let text = try await execute(lines.joined(separator: "; "), timeout: 90)
            guard text.contains("@@DONE ok") else { return "路由器没有回应，配置可能没写进去" }
            var got: [String: String] = [:]
            for raw in text.split(separator: "\n") {
                let parts = raw.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count == 3, parts[0].hasPrefix("@@") else { continue }
                let tag = String(parts[0].dropFirst(2))
                got["\(tag)|\(parts[1])"] = parts[2].trimmingCharacters(in: .whitespaces)
            }
            let labels = ["SSID": "名称", "HIDE": "隐藏开关", "ENC": "安全性",
                          "RBSS": "随机 BSSID", "OFF": "启用开关"]
            for check in checks {
                let slot = "\(check.tag)|\(check.section)"
                guard got[slot] != check.want else { continue }
                let what = labels[check.tag] ?? check.tag
                return "「\(check.section)」的\(what)没写进去（读回来是「\(got[slot] ?? "空")」）"
            }
            // 改名 / 换加密 / 换频段都要重建无线才对外可见；这一步会断线，见 reloadWireless
            await reloadWireless()
            // 界面自己 refresh（saveBand 的做法一致），这里不重复采一轮
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 频段级设置：信道 / 频宽 / 发射功率 / 允许 DFS 信道。
    ///
    /// 写的是 radio 段（`wireless.MT7993_1_1`），对应官方「无线配置」里那一页。
    /// 参数都是**已经决定好的值**（信道 `auto` 或数字、频宽数字、功率百分比），
    /// 界面那边负责把「自动 / 最大」这类说法翻成这里的值。
    ///
    /// `percentag_enable=1` 是这台固件的功率模式：`txpower` 按 1–100 的百分比读，
    /// 官方四档（最大 / 高 / 中 / 低）就是 100 / 75 / 50 / 25。
    @discardableResult
    func saveRadioSettings(_ band: WifiBandInfo, channel: String, width: String,
                           powerPercent: Int, dfs: Bool) async -> String? {
        guard connected else { return "还没连上路由器" }
        guard !band.radio.isEmpty else { return "读不到这个频段的配置段名，改不了" }
        let repeaterLocked = network.isRepeaterLocked(band: band.band)
        if !repeaterLocked {
            guard width.isEmpty || band.widthOptions.contains(width) else { return "这个频段不支持这一档频宽" }
        }

        let prefix = htmodePrefix(band.htmode)
        let htmode = width.isEmpty ? band.htmode : prefix + width
        let power = min(100, max(5, powerPercent))
        // 5G 才有 DFS 这一项；中继占用的频段不写信道 / 频宽 / DFS，仅调整发射功率。
        let writeDFS = !repeaterLocked && band.band == "5"

        var lines: [String] = []
        if !repeaterLocked {
            lines.append("uci -q set wireless.\(band.radio).channel=\(shQuote(channel))")
            if !htmode.isEmpty {
                lines.append("uci -q set wireless.\(band.radio).htmode=\(shQuote(htmode))")
            }
        }
        lines.append("uci -q set wireless.\(band.radio).txpower=\(shQuote(String(power)))")
        lines.append("uci -q set wireless.\(band.radio).percentag_enable='1'")
        if writeDFS {
            lines.append("uci -q set wireless.\(band.radio).dfs_enable='\(dfs ? "1" : "0")'")
        }
        lines.append("uci -q commit wireless")

        if !repeaterLocked {
            lines.append("echo \"@@CH $(uci -q get wireless.\(band.radio).channel)\"")
            if !htmode.isEmpty {
                lines.append("echo \"@@HT $(uci -q get wireless.\(band.radio).htmode)\"")
            }
        }
        lines.append("echo \"@@TP $(uci -q get wireless.\(band.radio).txpower)\"")
        if writeDFS {
            lines.append("echo \"@@DF $(uci -q get wireless.\(band.radio).dfs_enable)\"")
        }
        lines.append("echo @@DONE ok")

        do {
            let text = try await execute(lines.joined(separator: "; "), timeout: 60)
            guard text.contains("@@DONE ok") else { return "路由器没有回应，配置可能没写进去" }
            var got: [String: String] = [:]
            for raw in text.split(separator: "\n") {
                let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2, parts[0].hasPrefix("@@") else { continue }
                got[String(parts[0].dropFirst(2))] = parts[1].trimmingCharacters(in: .whitespaces)
            }
            if !repeaterLocked {
                if got["CH"] != channel {
                    return "信道没写进去（读回来是「\(got["CH"] ?? "空")」）"
                }
                if !htmode.isEmpty, got["HT"] != htmode {
                    return "频宽没写进去（读回来是「\(got["HT"] ?? "空")」）"
                }
            }
            if got["TP"] != String(power) {
                return "发射功率没写进去（读回来是「\(got["TP"] ?? "空")」）"
            }
            if writeDFS, got["DF"] != (dfs ? "1" : "0") {
                return "DFS 开关没写进去（读回来是「\(got["DF"] ?? "空")」）"
            }
            // 换信道 / 频宽一定要重建无线才生效；这一步会断线，见 reloadWireless
            await reloadWireless()
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 建一组附加网络（访客 / IoT / 多链路）：把模板段（GL 固件预留的 `guest2g` / `guest5g`、
    /// `wlanmld2g` / `wlanmld5g`）就地启用并改名，返回 `nil` 表示成功。
    ///
    /// 只用现成模板，不凭空造 `wifi-iface`：MTK 驱动的 `vifidx` 与 `ifname`
    /// 是固件分配好的，乱写会把主网络挤掉。
    ///
    /// **多链路的写法是 v3.4.8 从官方取证来的**，不是照参考项目猜的：
    ///
    /// | 来源 | 取到的东西 |
    /// | --- | --- |
    /// | 官方 APK 字符串池（REA `inspect_dart_aot`，Dart 3.7.2 / libapp.so arm64） | RPC `get_mlo_config` / `set_mlo_config`；字段 `mlo_band` / `mlo_bandsupport` / `mlo_enable` / `mlo_ssid` / `encryption_wifi_mlo` / `password_wifi_mlo`；页面 `mlo_add_page.dart` / `mlo_wireless_detail_page.dart`；模型 `MloWifiConfig.mloBand` |
    /// | 固件 `/usr/lib/oui-httpd/rpc/wifi`（luac 字符串表） | 同名方法；`mlo_ssid` / `mlo_encryption` / `mlo_key` / `mlo_hidden` / `mlo_init` / `mlo_iface_num` / `mlo_bandlist` / `not_selected_mlo_band`；`uci -q get mlo.global.support_bands` |
    /// | 真机 `uci show`（GL-MT3600BE，4.9.0 r1046） | `wireless.mld0`（`wifi-mld`，`iface='ra2 rai2'`、`mldgroup=1`）+ 成员 `wlanmld2g` / `wlanmld5g`（`mld='mld0'`、`network='lan'`、`vifidx=3`）+ **独立配置文件 `/etc/config/mlo`**（`mlo.global.support_bands`、`mlo.mld0.disabled`、`mld_macaddr`） |
    ///
    /// 关键点：MLO 的开关记在**两个**文件里——`wireless.mld0.disabled` 决定 hostapd 建不建这条
    /// MLD，`mlo.mld0.disabled` 是 GL 自己那份状态（官方 `get_mlo_config` 读的就是它）。
    /// 只写前者的后果是「无线页说开着、手机搜不到」——参考项目漏的正是这个文件。
    ///
    /// v3.4.8 修掉一个真 bug：探针原来写成 `grep -F "network='\\(net)'"`（两个反斜杠），
    /// Swift 里那是「反斜杠 + 字面 (net)」，`grep -F` 永远匹配不到，于是访客 / IoT 的
    /// 「添加」一律报「路由器上没有模板段」——那条路径从出生起就是死的。
    @discardableResult
    func createWifiGroup(_ kind: WifiNetGroup.Kind, ssid: String, key: String,
                         bands: Set<String> = [],
                         encryption: String? = nil) async -> String? {
        guard connected else { return "还没连上路由器" }
        let net = kind.networkName

        let name = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Wi-Fi 名称不能为空" }
        if name.count > 32 { return "Wi-Fi 名称不能超过 32 个字符" }
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)

        // 先问路由器：这组网络有哪些模板段。
        //   guest / iot → `network=guest|iot` 的 AP 段；
        //   多链路      → `mld='mld0'` 或 `mld0.iface` 里列到的网口（官方 set_mlo_config 同一套判据）。
        // 分两步跑，是因为把 for 循环拼进 `; ` 拼接的单行里会变成 `do;` 语法错误。
        let probe = "uci -q show wireless 2>/dev/null | grep -E "
            + "'\\.(band|device|network|mode|ifname|iface|mld|disabled|encryption|key|hidden)='"
        do {
            let raw = try await execute(probe, timeout: 20)
            var cfg: [String: [String: String]] = [:]
            for line in raw.split(separator: "\n") {
                let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                let path = pair[0].split(separator: ".").map(String.init)
                guard path.count == 3, path[0] == "wireless" else { continue }
                let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                cfg[path[1], default: [:]][path[2]] = value
            }
            let mldIfaces = (cfg["mld0"]?["iface"] ?? "")
                .split(separator: " ").map(String.init).filter { !$0.isEmpty }

            var candidates: [(section: String, opts: [String: String], band: String)] = []
            for (section, opts) in cfg where opts["mode"] == "ap" && !section.hasPrefix("mld") {
                let ifname = opts["ifname"] ?? ""
                let belongs: Bool
                if kind == .mlo {
                    belongs = mldIfaces.contains(ifname) || (opts["mld"] ?? "") == "mld0"
                } else {
                    belongs = opts["network"] == net
                }
                guard belongs else { continue }
                let band = bandLabel(cfg[opts["device"] ?? ""]?["band"] ?? "")
                candidates.append((section, opts, band))
            }
            // 6G → 5G → 2.4G，和官方页面里的顺序一致。
            candidates.sort { $0.band > $1.band }
            guard !candidates.isEmpty else {
                return "路由器上没有这组网络的模板段，先在路由器后台建一次再回来"
            }

            // 要开哪几个频段：没指定就全开；多链路少了两段就聚不起来（固件同样这么要求）。
            let wanted = candidates.filter { bands.isEmpty || bands.contains($0.band) }
            if kind == .mlo, wanted.count < 2 {
                return "多链路 (MLO) 至少要选两个频段，才能把两条链路聚起来"
            }
            let wantedSections = Set(wanted.map(\.section))

            // 模板里的加密方式决定要不要密码；没显式指定就不动它。
            let templateEnc = candidates.first.flatMap { $0.opts["encryption"] } ?? ""
            let finalEnc = encryption ?? templateEnc
            let needsKey = !finalEnc.isEmpty && finalEnc != "none"
            if needsKey, secret.count < 8 || secret.count > 63 { return "密码要 8–63 个字符" }

            var lines: [String] = []
            for item in candidates {
                let on = wantedSections.contains(item.section)
                lines.append("uci -q set wireless.\(item.section).ssid=\(shQuote(name))")
                if let encryption {
                    lines.append("uci -q set wireless.\(item.section).encryption=\(shQuote(encryption))")
                }
                if needsKey {
                    lines.append("uci -q set wireless.\(item.section).key=\(shQuote(secret))")
                } else {
                    lines.append("uci -q delete wireless.\(item.section).key 2>/dev/null; true")
                }
                lines.append("uci -q set wireless.\(item.section).hidden='0'")
                lines.append("uci -q set wireless.\(item.section).disabled='\(on ? "0" : "1")'")
                lines.append("uci -q set wireless.\(item.section).init='\(on ? "1" : "0")'")
                let radio = item.opts["device"] ?? ""
                if on, !radio.isEmpty {
                    lines.append("uci -q set wireless.\(radio).disabled='0'")
                }
            }
            if kind == .mlo {
                // 聚合段本身（`wireless.mld0`）的 ssid / 密码要和每个成员一字不差，
                // 否则 hostapd 起来时两条链路对不上同一个 MLD。
                lines.append("uci -q set wireless.mld0.ssid=\(shQuote(name))")
                if let encryption {
                    lines.append("uci -q set wireless.mld0.encryption=\(shQuote(encryption))")
                }
                if needsKey {
                    lines.append("uci -q set wireless.mld0.key=\(shQuote(secret))")
                } else {
                    lines.append("uci -q delete wireless.mld0.key 2>/dev/null; true")
                }
                lines.append("uci -q set wireless.mld0.hidden='0'")
                lines.append("uci -q set wireless.mld0.disabled='0'")
                // GL 自己那份状态（官方 get_mlo_config 读它）。个别固件没这个文件，判一下再写。
                lines.append("[ -f /etc/config/mlo ] && uci -q set mlo.mld0.disabled='0'")
                lines.append("[ -f /etc/config/mlo ] && uci -q commit mlo")
            } else if !net.isEmpty {
                lines.append("uci -q set network.\(net).disabled='0'")
                lines.append("uci -q commit network")
            }
            lines.append("uci -q commit wireless")
            // 桥接先起（不碰无线），hostapd 重启时才有地方挂 VAP。
            if !net.isEmpty { lines.append("ifup \(net) >/dev/null 2>&1") }

            // ---- 回读：每个模板段的开关状态 + 聚合段 + 独立 network 段 ----
            var expect: [(name: String, want: String)] = []
            for item in candidates {
                expect.append((item.section, wantedSections.contains(item.section) ? "0" : "1"))
                lines.append("echo \"@@RB \(item.section) $(uci -q get wireless.\(item.section).disabled)\"")
            }
            if kind == .mlo {
                expect.append(("mld0", "0"))
                lines.append("echo \"@@RB mld0 $(uci -q get wireless.mld0.disabled)\"")
                expect.append(("mlo.mld0", "0"))
                lines.append("[ -f /etc/config/mlo ] && echo \"@@RB mlo.mld0 $(uci -q get mlo.mld0.disabled)\"")
            }
            if !net.isEmpty {
                expect.append((net, "0"))
                lines.append("echo \"@@RB \(net) $(uci -q get network.\(net).disabled)\"")
            }
            lines.append("echo @@DONE ok")

            let text = try await execute(lines.joined(separator: "; "), timeout: 90)
            guard text.contains("@@DONE ok") else { return "路由器没有回应，配置可能没写进去" }
            var readBack: [String: String] = [:]
            for raw in text.split(separator: "\n") {
                let parts = raw.split(separator: " ").map(String.init)
                guard parts.count >= 3, parts[0] == "@@RB" else { continue }
                readBack[parts[1]] = parts[2].trimmingCharacters(in: .whitespaces)
            }
            for (tag, want) in expect {
                // `mlo.mld0` 只在带 `/etc/config/mlo` 的固件上才有，读不到不算失败。
                if tag == "mlo.mld0", readBack[tag] == nil { continue }
                guard readBack[tag] == want else {
                    let got = readBack[tag] ?? "空"
                    let label = (tag == "mld0" || tag == "mlo.mld0") ? "聚合段" : tag
                    return "「\(label)」没写进去（读回来是「\(got)」）"
                }
            }
            // 新建的网络要靠重启无线才对外广播；这一步会断线，见 reloadWireless
            await reloadWireless()
            // 界面自己 refresh（saveBand 的做法一致），这里不重复采一轮
            return nil
        } catch {
            return describe(error)
        }
    }

    // MARK: - 中继（写）

    /// 写「全局」选项：启用中继 / 切换模式 / 频段选择 / 智能重连。
    ///
    /// **v3.3.12 起和网络参数分开**。固件里这是两条不同的通道：
    ///
    /// | 通道 | 管什么 |
    /// | --- | --- |
    /// | `uci set repeater.@main[0].*` + `ubus call repeater reload` | `auto` / `lock_band` / `smart_reconnect` / `disabled` |
    /// | `ubus call repeater connect {...}` | `ssid` / `key` / `bssid` / `disguise` / `auto_portal` / `macaddr` / `remember` |
    ///
    /// 依据是固件自己的实现（`/usr/lib/oui-httpd/rpc/repeater` 的字符串表）：
    /// `reload` 旁边只有 `lock_band` / `smart_reconnect` / `dfs_support`，
    /// 而 `connect` 旁边是 `key` / `disguise` / `auto_portal` / `macaddr` / `remember`。
    /// v3.3.11 及以前把所有项都塞进 uci 再 `reload`，于是「启用伪装」「公共热点认证模式」
    /// 明明写进了 `/etc/config/repeater`，运行态却一直是老值——用户 2026-11-25
    /// 说的「很多时候修改不起作用」就是这一步。网络参数改走 `connect`，见
    /// `applyRepeaterNetwork`。
    @discardableResult
    func applyRepeaterOptions(autoSwitch: Bool,
                              lockBand: String,
                              smartReconnect: Bool,
                              enabled: Bool) async -> String? {
        guard connected else { return "还没连上路由器" }

        let autoVal = autoSwitch ? "1" : "0"
        var lines: [String] = []
        // `@main[0]` 是出厂就有的段；万一没有（被重置过），先补一个再写。
        lines.append("uci -q get repeater.@main[0] >/dev/null 2>&1 || uci -q add repeater main")
        lines.append("uci -q set repeater.@main[0].auto='\(autoVal)'")
        lines.append("uci -q set repeater.@main[0].lock_band=\(shQuote(lockBand))")
        lines.append("uci -q set repeater.@main[0].smart_reconnect='\(smartReconnect ? "1" : "0")'")
        lines.append("uci -q set repeater.@main[0].disabled='\(enabled ? "0" : "1")'")
        lines.append("uci -q commit repeater")
        if enabled {
            // 防止历史旧版遗留的 `network.wwan.disabled='1'` 锁死中继接口。
            lines.append("if [ \"$(uci -q get network.wwan.disabled 2>/dev/null)\" = '1' ]; then uci -q delete network.wwan.disabled; uci -q commit network; fi")
        }
        lines.append("sync")
        // 必须通知 gl-repeater 守护进程重载配置，否则新策略不进内存。
        lines.append("ubus call repeater reload >/dev/null 2>&1")
        if !enabled {
            lines.append("ubus call repeater disconnect >/dev/null 2>&1")
        }
        lines.append("echo @@AUTO; uci -q get repeater.@main[0].auto")
        lines.append("echo @@BAND; uci -q get repeater.@main[0].lock_band")
        lines.append("echo @@SMART; uci -q get repeater.@main[0].smart_reconnect")
        lines.append("echo @@OFF; uci -q get repeater.@main[0].disabled")
        lines.append("echo @@DONE")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 40))
            func read(_ key: String) -> String {
                (sections[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard read("AUTO") == autoVal else { return "「自动切换网络」没写进去" }
            guard read("BAND") == lockBand else { return "「频段选择」没写进去" }
            guard read("SMART") == (smartReconnect ? "1" : "0") else { return "「智能重连」没写进去" }
            guard read("OFF") == (enabled ? "0" : "1") else { return "中继开关没写进去" }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 断开并关闭中继（对齐 `/etc/gl-switch.d/repeater.sh off`，绝不误锁以太网）。
    @discardableResult
    func disconnectRepeater() async -> String? {
        guard connected else { return "还没连上路由器" }
        let lines = [
            "uci -q get repeater.@main[0] >/dev/null 2>&1 || uci -q add repeater main",
            "uci -q set repeater.@main[0].disabled='1'",
            "uci -q commit repeater",
            "sync",
            "ubus call repeater reload >/dev/null 2>&1",
            "ubus call repeater disconnect >/dev/null 2>&1",
            "sleep 1",
            "echo @@OFF; uci -q get repeater.@main[0].disabled",
            "echo @@ST; ubus call repeater status 2>/dev/null | jsonfilter -e '@.state_s'"
        ]
        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 40))
            let off = (sections["OFF"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard off == "1" else { return "没能关闭中继（disabled=\(off)）" }
            let state = (sections["ST"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if state == "connected" { return "中继尚未断开，请再试一次" }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 写「当前这条上级网络」的参数：官方 `ubus call repeater connect {...}`。
    @discardableResult
    func applyRepeaterNetwork(ssid: String, key: String, bssid: String,
                              disguise: Bool, autoPortal: Bool,
                              macMode: String? = nil, macAddress: String? = nil,
                              band: String? = nil) async -> String? {
        guard connected else { return "还没连上路由器" }
        let name = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "上级网络名称不能为空" }
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !secret.isEmpty, secret.count < 8 || secret.count > 63 {
            return "密码要 8–63 个字符"
        }
        let locked = bssid.trimmingCharacters(in: .whitespaces)

        var payload: [String: Any] = [
            "ssid": name,
            "key": secret,
            "protocol": "dhcp",
            "disguise": disguise,
            "auto_portal": autoPortal,
            "remember": true,
        ]
        if !locked.isEmpty { payload["bssid"] = locked }

        // 对齐固件 `oui-httpd/rpc/repeater`：macaddr 必须是 JSON 对象而不是 `"r,..."` 扁平串。
        let chosenMode = macMode ?? network.repeater.macMode
        let rawMac = macAddress ?? network.repeater.macAddress
        switch chosenMode {
        case "random":
            let addr = RepeaterInfo.normalizedMAC(rawMac) ?? RepeaterInfo.randomLocalMAC()
            payload["macaddr"] = ["mode": "random", "macaddr": addr, "update": "none"]
        case "clone", "manual":
            guard let addr = RepeaterInfo.normalizedMAC(rawMac) else {
                return "MAC 地址格式不正确（需为 XX:XX:XX:XX:XX:XX）"
            }
            payload["macaddr"] = ["mode": chosenMode, "macaddr": addr, "update": "none"]
        default:
            payload["macaddr"] = ["mode": "default"]
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return "参数序列化失败"
        }

        var lines: [String] = []
        lines.append("uci -q get repeater.@main[0] >/dev/null 2>&1 || uci -q add repeater main")
        lines.append("uci -q set repeater.@main[0].disabled='0'")
        if let band {
            lines.append("uci -q set repeater.@main[0].lock_band=\(shQuote(band))")
        }
        lines.append("uci -q commit repeater")
        lines.append("if [ \"$(uci -q get network.wwan.disabled 2>/dev/null)\" = '1' ]; then uci -q delete network.wwan.disabled; uci -q commit network; ubus call network.interface.wwan up >/dev/null 2>&1; fi")
        lines.append("sync")
        lines.append("ubus call repeater reload >/dev/null 2>&1")
        lines.append("ubus call repeater connect \(shQuote(json))")
        lines.append("k=0; while [ $k -lt 10 ]; do k=$((k+1)); [ \"$(ubus call repeater status 2>/dev/null | jsonfilter -e '@.state_s')\" = connected ] && break; sleep 3; done")
        lines.append("S=$(ubus call repeater status 2>/dev/null)")
        lines.append("echo @@DIS; printf '%s' \"$S\" | jsonfilter -e '@.config.disguise' 2>/dev/null")
        lines.append("echo @@PORTAL; printf '%s' \"$S\" | jsonfilter -e '@.config.auto_portal' 2>/dev/null")
        lines.append("echo @@STATE; printf '%s' \"$S\" | jsonfilter -e '@.state_s' 2>/dev/null")
        lines.append("echo @@SSID; printf '%s' \"$S\" | jsonfilter -e '@.ssid' 2>/dev/null")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 120))
            func read(_ key: String) -> String {
                (sections[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let state = read("STATE")
            if state != "connected" {
                return "配置已写入，但中继没连上（状态：\(state.isEmpty ? "无响应" : state)）"
            }
            if read("DIS") != (disguise ? "true" : "false") {
                return "「启用伪装」没生效（当前 \(read("DIS").isEmpty ? "无" : read("DIS"))）"
            }
            if read("PORTAL") != (autoPortal ? "true" : "false") {
                return "「公共热点认证模式」没生效（当前 \(read("PORTAL").isEmpty ? "无" : read("PORTAL"))）"
            }
            let liveSSID = read("SSID")
            if !liveSSID.isEmpty, liveSSID != name {
                return "连上的是「\(liveSSID)」，不是「\(name)」"
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 忽略（删除）一条已保存的上级网络。
    @discardableResult
    func forgetRepeaterNetwork(ssid: String, bssid: String = "") async -> String? {
        guard connected else { return "还没连上路由器" }
        var lines: [String] = []
        let targetBssid = bssid.trimmingCharacters(in: .whitespaces).lowercased()
        let isCurrent = !ssid.isEmpty && ssid == network.repeater.ssid &&
            (targetBssid.isEmpty || targetBssid == network.repeater.currentBSSID.lowercased()
                || targetBssid == network.repeater.bssid.lowercased())
        if isCurrent {
            lines.append("ubus call repeater disconnect >/dev/null 2>&1")
        }
        // 倒序删除匹配段号，避免删除低索引导致高位偏移。
        if targetBssid.isEmpty {
            lines.append("for i in $(uci -q show repeater | grep -o 'repeater\\.@network\\[[0-9]*\\]\\.ssid' | grep -o '[0-9]\\+' | sort -rn); do [ \"$(uci -q get repeater.@network[$i].ssid 2>/dev/null)\" = \(shQuote(ssid)) ] && uci -q delete repeater.@network[$i]; done")
        } else {
            lines.append("for i in $(uci -q show repeater | grep -o 'repeater\\.@network\\[[0-9]*\\]\\.ssid' | grep -o '[0-9]\\+' | sort -rn); do s=$(uci -q get repeater.@network[$i].ssid 2>/dev/null); b=$(uci -q get repeater.@network[$i].bssid 2>/dev/null | tr 'A-Z' 'a-z'); [ \"$s\" = \(shQuote(ssid)) ] && { [ \"$b\" = \(shQuote(targetBssid)) ] || [ -z \"$b\" ]; } && uci -q delete repeater.@network[$i]; done")
        }
        lines.append("uci -q commit repeater; sync; ubus call repeater reload >/dev/null 2>&1")
        lines.append("left=0; for i in $(uci -q show repeater | grep -o 'repeater\\.@network\\[[0-9]*\\]\\.ssid' | grep -o '[0-9]\\+' | sort -u); do s=$(uci -q get repeater.@network[$i].ssid 2>/dev/null); if [ \"$s\" = \(shQuote(ssid)) ]; then left=$((left+1)); fi; done")
        lines.append("echo @@GONE $left")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 40))
            let left = (sections["GONE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if targetBssid.isEmpty {
                return left == "0" || left.isEmpty ? nil : "没删掉，请再试一次"
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 以太网的「怎么拿地址」（官方 `ethernet_protocol_set_page.dart` 那一页）。
    ///
    /// 写入时同步清掉 `network.wan.disabled`（消除历史版本切换方式遗留的锁死），
    /// 只要 WAN 口插着网线，无论当前默认路由在中继还是有线，均重载网络并拉起 `wan` 使配置立即生效。
    @discardableResult
    func applyEthernetConfig(proto: String, ip: String, mask: String,
                             gateway: String, dns: String) async -> String? {
        guard connected else { return "还没连上路由器" }
        let mode = (proto == "static") ? "static" : "dhcp"
        let ipv4 = ip.trimmingCharacters(in: .whitespaces)
        let maskv4 = mask.trimmingCharacters(in: .whitespaces)
        let gatewayv4 = gateway.trimmingCharacters(in: .whitespaces)
        let dnsv4 = dns.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == " " || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }

        if mode == "static" {
            for (label, value) in [("IP 地址", ipv4), ("子网掩码", maskv4), ("默认网关", gatewayv4)] {
                guard isIPv4(value) else {
                    return "\(label)「\(value.isEmpty ? "空" : value)」不是合法的 IPv4 地址"
                }
            }
            for one in dnsv4 where !isIPv4(one) {
                return "DNS「\(one)」不是合法的 IPv4 地址"
            }
        }

        var lines: [String] = [
            "uci -q delete network.wan.disabled 2>/dev/null; true",
            "uci -q set network.wan.proto=\(shQuote(mode))"
        ]
        if mode == "static" {
            lines.append("uci -q set network.wan.ipaddr=\(shQuote(ipv4))")
            lines.append("uci -q set network.wan.netmask=\(shQuote(maskv4))")
            lines.append("uci -q set network.wan.gateway=\(shQuote(gatewayv4))")
            if dnsv4.isEmpty {
                lines.append("uci -q delete network.wan.dns 2>/dev/null; true")
            } else {
                lines.append("uci -q set network.wan.dns=\(shQuote(dnsv4.joined(separator: " ")))")
            }
        } else {
            lines.append("uci -q delete network.wan.ipaddr 2>/dev/null; true")
            lines.append("uci -q delete network.wan.netmask 2>/dev/null; true")
            lines.append("uci -q delete network.wan.gateway 2>/dev/null; true")
            lines.append("uci -q delete network.wan.dns 2>/dev/null; true")
        }
        lines.append("uci -q commit network")
        lines.append("echo @@WROTE")

        do {
            guard try await execute(lines.joined(separator: "; "), timeout: 40).contains("@@WROTE") else {
                return "配置没写进去，请再试一次"
            }
            let readback = (try? await execute([
                "echo @@P; uci -q get network.wan.proto",
                "echo @@IP; uci -q get network.wan.ipaddr",
                "echo @@MK; uci -q get network.wan.netmask",
                "echo @@GW; uci -q get network.wan.gateway",
                "echo @@DN; uci -q get network.wan.dns"
            ].joined(separator: "; "), timeout: 30)) ?? ""
            let got = parseSections(readback)
            func value(_ key: String) -> String {
                (got[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard value("P") == mode else {
                return "协议没写进去（读回来是「\(value("P"))」）"
            }
            if mode == "static", value("IP") != ipv4 {
                return "IP 没写进去（读回来是「\(value("IP"))」）"
            }

            // 只要 WAN 口插着网线，不论当前默认路由是不是有线，均重载网络并拉起 `wan` 使新配置立刻生效。
            var plugged = network.wanCable
            if !plugged {
                plugged = await cablePluggedIn()
            }
            guard plugged else { return nil }
            _ = try? await execute("/etc/init.d/network reload >/dev/null 2>&1; sleep 1", timeout: 30)
            for _ in 0..<2 {
                _ = try? await execute("ifdown wan >/dev/null 2>&1; sleep 1; ifup wan >/dev/null 2>&1; sleep 4",
                                       timeout: 40)
                if await isInterfaceUp("wan") { return nil }
            }
            return "配置已保存，但 WAN 口还没拿到地址——请检查网线对端或 DHCP/静态参数"
        } catch {
            return describe(error)
        }
    }

    /// 启用或停用以太网（WAN 口）：只动 `network.wan.disabled`，绝不锁死 `wwan` 中继。
    @discardableResult
    func setEthernetEnabled(_ enabled: Bool) async -> String? {
        guard connected else { return "还没连上路由器" }
        let lines: [String] = enabled ? [
            "uci -q delete network.wan.disabled 2>/dev/null; true",
            "uci -q commit network",
            "/etc/init.d/network reload >/dev/null 2>&1",
            "sleep 1",
            "ifup wan >/dev/null 2>&1",
            "sleep 3",
            "echo @@DIS; uci -q get network.wan.disabled"
        ] : [
            "uci -q set network.wan.disabled='1'",
            "uci -q commit network",
            "ifdown wan >/dev/null 2>&1",
            "/etc/init.d/network reload >/dev/null 2>&1",
            "echo @@DIS; uci -q get network.wan.disabled"
        ]
        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 50))
            let dis = (sections["DIS"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if enabled {
                guard dis != "1" else { return "没能启用以太网口" }
            } else {
                guard dis == "1" else { return "没能停用以太网口" }
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 有线口上到底插没插网线（`ubus network.device status` 优先，退回 sysfs `carrier`）。
    private func cablePluggedIn() async -> Bool {
        let cmd = [
            "D=$(uci -q get network.wan.device)",
            "[ -n \"$D\" ] || D=eth0",
            "C=$(ubus call network.device status '{\"name\":\"'\"$D\"'\"}' 2>/dev/null | jsonfilter -e '@.carrier' 2>/dev/null)",
            "if [ \"$C\" = true ]; then echo 1; elif [ \"$C\" = false ]; then echo 0; else cat /sys/class/net/$D/carrier 2>/dev/null; fi"
        ].joined(separator: "; ")
        guard let text = try? await execute(cmd, timeout: 15) else { return false }
        return text.contains("1")
    }

    /// 问 netifd：这条接口现在是不是真的起来了（`up` 为 `true` 才算）。
    private func isInterfaceUp(_ name: String) async -> Bool {
        let cmd = "ubus call network.interface.\(name) status 2>/dev/null | jsonfilter -e '@.up'"
        guard let text = try? await execute(cmd, timeout: 15) else { return false }
        return text.contains("true")
    }

    // MARK: - 手机 USB 热点共享（v3.2.2）

    /// 连接手机 USB 热点共享：建 `network.tethering` 接口并同步开启 `tethering.@main[0].auto='1'`。
    func connectTethering(_ device: String) async -> (error: String?, note: String?) {
        guard connected else { return (error: "还没连上路由器", note: nil) }
        let name = device.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty,
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
            return (error: "网卡名不对劲（\(device)），不敢往上写", note: nil)
        }

        let lines = [
            "uci -q get tethering.@main[0] >/dev/null 2>&1 || uci -q add tethering main",
            "uci -q set tethering.@main[0].auto='1'",
            "uci -q commit tethering",
            "M=$(uci -q get kmwan.tethering.metric 2>/dev/null); [ -n \"$M\" ] || M=30",
            "uci -q delete network.tethering",
            "uci -q set network.tethering='interface'",
            "uci -q set network.tethering.proto='dhcp'",
            "uci -q set network.tethering.ifname='\(name)'",
            "uci -q set network.tethering.metric=\"$M\"",
            "uci -q set network.tethering.disabled='0'",
            "uci -q commit network",
            "Z=''; for s in $(uci -q show firewall | grep '\\.network=' | awk -F. '{print $2}'); do case \" $(uci -q get \"firewall.$s.network\") \" in *' wwan '*) Z=$s;; esac; done",
            "[ -n \"$Z\" ] && case \" $(uci -q get \"firewall.$Z.network\") \" in *' tethering '*) ;; *) uci -q add_list \"firewall.$Z.network=tethering\";; esac",
            "uci -q commit firewall",
            "/etc/init.d/network reload >/dev/null 2>&1",
            "/etc/init.d/firewall reload >/dev/null 2>&1",
            "ifup tethering >/dev/null 2>&1",
            "sleep 3",
            "echo @@IFN; uci -q get network.tethering.ifname",
            "echo @@PROTO; uci -q get network.tethering.proto",
            "echo @@DIS; uci -q get network.tethering.disabled",
            "echo @@FW; uci -q get \"firewall.$Z.network\"",
            "echo @@ST; ubus call network.interface.tethering status 2>/dev/null"
        ]

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 90))
            func read(_ key: String) -> String {
                (sections[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard read("IFN") == name else {
                return (error: "接口没写成 \(name)（读回来是「\(read("IFN"))」）", note: nil)
            }
            guard read("PROTO") == "dhcp" else {
                return (error: "协议没写成 DHCP（读回来是「\(read("PROTO"))」）", note: nil)
            }
            guard read("DIS") == "0" else {
                return (error: "接口被标成了停用（disabled=\(read("DIS"))）", note: nil)
            }

            let state = json(read("ST"))
            var ip = ""
            if let list = state?["ipv4-address"] as? [[String: Any]],
               let first = list.first,
               let address = first["address"] as? String, !address.isEmpty {
                ip = address
            }
            let up = (state?["up"] as? Bool) ?? false
            if up, !ip.isEmpty { return (error: nil, note: ip) }
            if up { return (error: nil, note: "等手机分配地址") }
            return (error: nil, note: "接口还没起来，确认手机上「USB 网络共享」是开着的")
        } catch {
            return (error: describe(error), note: nil)
        }
    }

    /// 断开手机热点共享：停用接口并写入 `tethering.@main[0].auto='0'`，防止热插拔自动拉回。
    func disconnectTethering() async -> String? {
        guard connected else { return "还没连上路由器" }
        let lines = [
            "uci -q get tethering.@main[0] >/dev/null 2>&1 || uci -q add tethering main",
            "uci -q set tethering.@main[0].auto='0'",
            "uci -q commit tethering",
            "uci -q set network.tethering.disabled='1'",
            "uci -q commit network",
            "ifdown tethering >/dev/null 2>&1",
            "/etc/init.d/network reload >/dev/null 2>&1",
            "echo @@DIS; uci -q get network.tethering.disabled"
        ]
        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 60))
            let disabled = (sections["DIS"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard disabled == "1" else {
                return "没能停用热点共享（读回来是「\(disabled)」）"
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 扫描周边 Wi-Fi（官方接口 `ubus call repeater surveys`）。
    ///
    /// **按需调用，不进轮询**：这台机器周边 51 个网络，原始输出 21 KB，
    /// 每秒轮询一次纯属浪费。切到「可用网络」时才拉一次。
    func loadRepeaterSurveys() async -> [RepeaterSurvey] {
        guard connected else { return [] }
        guard let raw = try? await execute(
            "ubus call repeater surveys 2>/dev/null | jsonfilter -e '@.surveys.*.*' 2>/dev/null",
            timeout: 30
        ) else { return [] }
        var out: [RepeaterSurvey] = []
        for line in raw.split(separator: "\n") {
            let text = String(line).trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("{"),
                  let data = text.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            var survey = RepeaterSurvey()
            survey.ssid = (object["ssid"] as? String) ?? ""
            survey.bssid = (object["bssid"] as? String) ?? ""
            survey.signal = Int((object["signal"] as? Double) ?? 0)
            survey.band = (object["band"] as? String) ?? ""
            survey.channel = Int((object["channel"] as? Double) ?? 0)
            survey.secured = ((object["caps"] as? [String: Any])?["PRIVACY"] as? Bool) ?? false
            if survey.ssid.isEmpty { continue }
            out.append(survey)
        }
        // 信号强的排前面，同信号按名字排。
        out.sort { lhs, rhs in
            if lhs.signal != rhs.signal { return lhs.signal > rhs.signal }
            return lhs.ssid < rhs.ssid
        }
        return out
    }

    /// `2g` / `5g` / `6g` / 空 → 界面上的说法。
    static func bandName(_ code: String) -> String {
        switch code.lowercased() {
        case "2g": return "2.4G"
        case "5g": return "5G"
        case "6g": return "6G"
        default: return "自动（没锁频段）"
        }
    }

    /// 只切某个频段的开关（列表里那个 Toggle 用）。其余字段原样传回去。
    @discardableResult
    func setBandEnabled(_ band: WifiBandInfo, _ on: Bool) async -> String? {
        await saveBand(band, ssid: band.ssid, key: band.key,
                       hidden: band.hidden, enabled: on)
    }

    /// `/etc/config/gl-client` 只有在**第一次**改设备名 / 归类的时候才会被建出来。
    ///
    /// GL 4.9.0 的出厂镜像里没有这个文件，官方自己的实现（
    /// `/usr/lib/oui-httpd/rpc/clients`）是「先 `touch` 一个空文件再 `uci add`」。
    /// 少了这一步，`uci add gl-client client` 返回 3（`uci: Entry not found`），
    /// 而且**不会顺手把文件建出来**——于是改名、改类型全都在回读那一步失败，
    /// 界面报「没写进去」。2026-11-17 用户报的「改不了名称 / 设备类型也改不了」
    /// 就是这个（当时路由器的 `/etc/config/gl-client` 根本不存在）。
    private var ensureGlClientConfig: String {
        "[ -f /etc/config/gl-client ] || touch /etc/config/gl-client"
    }

    /// 给一台设备改名（写 `gl-client` 的 `alias`，官方 App 显示的也是这一项）。
    /// 传空字符串等于清掉别名，界面退回 IP / MAC。
    @discardableResult
    func renameClient(mac: String, name: String) async -> String? {
        guard connected else { return "还没连上路由器" }
        let target = mac.uppercased()
        guard target.count == 17 else { return "这台设备没有可用的 MAC" }
        let alias = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if alias.count > 32 { return "名称不能超过 32 个字符" }

        var lines: [String] = []
        // 先把配置文件备好（旧固件上这个文件可能还不存在，见上面 `ensureGlClientConfig`）。
        lines.append(ensureGlClientConfig)
        // 先按 MAC 找已有的段；没有就新建一段——GL 自己的客户端表也是这么存的。
        lines.append("S=$(uci -q show gl-client 2>/dev/null | grep -i \(shQuote(target)) | head -1 | cut -d. -f2)")
        lines.append("if [ -z \"$S\" ]; then uci -q add gl-client client >/dev/null; S=@client[-1]; uci -q set gl-client.$S.mac=\(shQuote(target)); fi")
        if alias.isEmpty {
            lines.append("uci -q delete gl-client.$S.alias")
        } else {
            lines.append("uci -q set gl-client.$S.alias=\(shQuote(alias))")
        }
        lines.append("uci -q commit gl-client")
        // 回读时重新按 MAC 找段名：新加的段在提交后索引会变，别拿旧变量去读。
        lines.append("S2=$(uci -q show gl-client 2>/dev/null | grep -i \(shQuote(target)) | head -1 | cut -d. -f2)")
        lines.append("echo @@ALIAS; uci -q get gl-client.$S2.alias 2>/dev/null")
        lines.append("ubus -t 5 call gl-clients sync >/dev/null 2>&1")
        lines.append("echo @@DONE ok")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 40))
            guard (sections["DONE"] ?? "").contains("ok") else { return "路由器没有回应，名称可能没写进去" }
            let back = (sections["ALIAS"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard back == alias else { return "名称没写进去（读回来是「\(back)」）" }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 禁止 / 允许一台设备上网。
    ///
    /// 走 GL 的黑名单：内核模块读 `/proc/gl-black_white_list/control`，
    /// 配置面是 `gl-black_white_list` 里那一个个 `list mac`，
    /// 改完必须重启这支服务才会推到内核（直接 `uci commit` 是不生效的）。
    @discardableResult
    func setClientBlocked(mac: String, blocked: Bool) async -> String? {
        guard connected else { return "还没连上路由器" }
        let target = mac.uppercased()
        guard target.count == 17 else { return "这台设备没有可用的 MAC" }

        var lines: [String] = []
        if blocked {
            lines.append("uci -q add_list gl-black_white_list.black.mac=\(shQuote(target))")
        } else {
            lines.append("uci -q del_list gl-black_white_list.black.mac=\(shQuote(target))")
        }
        lines.append("uci -q commit gl-black_white_list")
        lines.append("/etc/init.d/gl-black_white_list restart >/dev/null 2>&1")
        lines.append("sleep 1")
        // 回读两处：配置里还有没有这个 MAC、内核名单里挂上了没有。
        lines.append("echo @@CFG; uci -q show gl-black_white_list 2>/dev/null | grep -ci \(shQuote(target))")
        lines.append("echo @@KERNEL; grep -ci \(shQuote(target)) /proc/gl-black_white_list/list 2>/dev/null")
        lines.append("echo @@DONE ok")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 40))
            guard (sections["DONE"] ?? "").contains("ok") else { return "路由器没有回应，名单可能没改" }
            let config = Int(firstLine(sections["CFG"])) ?? 0
            let kernel = Int(firstLine(sections["KERNEL"])) ?? 0
            if blocked, config == 0 { return "没写进黑名单" }
            if !blocked, config > 0 { return "黑名单里还有这台设备" }
            // 内核那层要等防火墙/驱动下一次同步；写进去了但还没生效时如实说。
            if blocked, kernel == 0 {
                return "已加入黑名单，但内核还没挂上，可能要再点一次或重启路由器"
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 改一台设备的类型。
    ///
    /// 固件的 `gl-clients` ubus **没有 set 接口**（`ubus -v list gl-clients` 只有
    /// list / sync / remove_offline / clean_traffic…），类型只躺在
    /// `/etc/config/gl-client` 的 `class` 里，所以直接改 UCI 再 commit——
    /// 官方 App 那个「修改客户端设备」写的是同一个地方。
    /// 这台设备还没有配置段时（固件还没给它建档）现建一个，只写 mac + class。
    @discardableResult
    func setClientClass(mac: String, value: String) async -> String? {
        guard connected else { return "还没连上路由器" }
        let target = mac.uppercased()
        guard target.count == 17 else { return "这台设备没有可用的 MAC" }
        guard let picked = ClientClass(rawValue: value) else { return "不认识这个设备类型" }

        // 段名形如 `gl-client.@client[2]`。锚定行首再按 MAC 找第一条，
        // 然后只留前两段——不锚定的话 mac 值里也有点，`cut` 会切错位置。
        //
        // ⚠️ 赋值时**不能**再套 shell 单引号：`uci set "x.class='phone'"`
        // 里那对单引号在双引号内是字面量，uci 会把引号一起存进配置
        // （2026-11-16 在路由器上试出来的，回读是 `'laptop'` 而不是 `laptop`）。
        // `@client[-1]` 里的方括号也一样要用双引号包住，否则 shell 当通配符。
        let pattern = "^gl-client\\.[^.]*\\.mac='" + target + "'$"
        var lines: [String] = []
        // 老固件上还没有这个配置文件时先建出来，否则 `uci add` 直接失败（见 `ensureGlClientConfig`）。
        lines.append(ensureGlClientConfig)
        lines.append("S=$(uci -q show gl-client 2>/dev/null | grep -i \(shQuote(pattern)) | cut -d. -f1,2 | head -1)")
        // 「默认」在官方那套里不是写 `default` 这个值，而是**干脆不写 class**：
        // 实测没改过类型的设备，`clients.get_list` 返回的 class 是 null；
        // 网页后台 app.js 里的 `clientTypes` 也只有 15 项真值，没有 default，
        // 写进去会被原样当英文显示。所以选「默认」= 删掉这条属性。
        if picked == .auto {
            lines.append("[ -n \"$S\" ] && uci -q delete \"$S.class\"")
            lines.append("[ -z \"$S\" ] && uci -q add gl-client client && uci -q set \"gl-client.@client[-1].mac=\(target)\"")
        } else {
            lines.append("[ -n \"$S\" ] && uci -q set \"$S.class=\(picked.rawValue)\"")
            lines.append("[ -z \"$S\" ] && uci -q add gl-client client && uci -q set \"gl-client.@client[-1].mac=\(target)\" && uci -q set \"gl-client.@client[-1].class=\(picked.rawValue)\"")
        }
        lines.append("uci -q commit gl-client")
        // v3.3.10：官方 RPC 的 clients.set_info 在 commit 之后还会 ubus sync 一次，
        // 让官方 App / 网页后台立刻拿到新类型。我们以前只写 UCI，官方列表要等它
        // 自己重载才认，补上这一步。sync 失败不影响配置本身，所以吞掉错误。
        lines.append("ubus -t 5 call gl-clients sync >/dev/null 2>&1")
        // 回读：段存在就读段里的值，新建的读最后一段。读到什么才算数，不听 exit code。
        lines.append("echo @@CLS; [ -n \"$S\" ] && uci -q get \"$S.class\"; [ -z \"$S\" ] && uci -q get \"gl-client.@client[-1].class\"")
        lines.append("echo @@DONE ok")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 40))
            guard (sections["DONE"] ?? "").contains("ok") else { return "路由器没有回应，类型可能没改" }
            let written = firstLine(sections["CLS"])
            // 「默认」写完之后 class 本来就该是空的，不能拿 "default" 去比。
            let expected = picked == .auto ? "" : picked.rawValue
            if written != expected {
                return "回读到的类型是「\(written.isEmpty ? "空" : written)」，没写进去"
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 给一台设备绑一个固定的局域网地址（DHCP 保留地址），传空字符串表示取消。
    ///
    /// 写的是 `dhcp` 里的 `host` 段——`config host` 的 `mac` + `ip` 就是 OpenWrt
    /// 原生的静态绑定，也是 GL 官方 App 里「保留 IP 地址」那条。
    /// **commit 之后必须重启 dnsmasq**：它按配置生成 `/tmp/hosts/` 里的静态租约，
    /// 只提交不重启，下一次租约续期之前这台设备还是拿旧地址。
    @discardableResult
    func setReservedIP(mac: String, ip: String) async -> String? {
        guard connected else { return "还没连上路由器" }
        let target = mac.uppercased()
        guard target.count == 17 else { return "这台设备没有可用的 MAC" }
        let value = ip.trimmingCharacters(in: .whitespaces)
        if !value.isEmpty, !isIPv4(value) { return "地址要写成 192.168.8.x 这样" }

        var lines: [String] = []
        // 先按 MAC 找已有的 host 段（`dhcp.@host[1].mac` → 段名 `@host[1]`）。
        lines.append("S=$(uci -q show dhcp 2>/dev/null | grep -i \(shQuote(target)) | grep '@host' | head -1 | cut -d. -f2)")
        if value.isEmpty {
            // 取消绑定：只删 `ip` 这一项。**整段删掉会连带删掉 GL 存进去的
            // `routelink_alias`**（官方的设备名就写在这个 host 段里），
            // 所以只在「这段除了 mac 什么都没有」时才整段清掉。
            lines.append("if [ -n \"$S\" ]; then uci -q delete dhcp.$S.ip; C=$(uci -q show dhcp.$S 2>/dev/null | grep -c '='); if [ \"$C\" -le 2 ]; then uci -q delete dhcp.$S; fi; fi")
        } else {
            lines.append("if [ -z \"$S\" ]; then uci -q add dhcp host >/dev/null; S=@host[-1]; uci -q set dhcp.$S.mac=\(shQuote(target)); fi")
            lines.append("uci -q set dhcp.$S.ip=\(shQuote(value))")
        }
        lines.append("uci -q commit dhcp")
        lines.append("/etc/init.d/dnsmasq restart >/dev/null 2>&1")
        lines.append("sleep 1")
        // 回读：先按 MAC 重新定位段名（提交后匿名段可能被改名成 `cfg0cfe63`），
        // 再读这一段自己的 `ip`。**不能**用「grep MAC 再 grep ip」——ip 那一行
        // 里没有 MAC，两条件永远不可能同时成立（v2.8.0 在这上面栽过一次）。
        lines.append("S2=$(uci -q show dhcp 2>/dev/null | grep -i \(shQuote(target)) | grep '@host' | head -1 | cut -d. -f2)")
        lines.append("echo @@RES; uci -q get dhcp.$S2.ip 2>/dev/null")
        lines.append("echo @@DONE ok")

        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 45))
            guard (sections["DONE"] ?? "").contains("ok") else { return "路由器没有回应，保留地址可能没写进去" }
            let back = (sections["RES"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard back == value else {
                return value.isEmpty ? "没有清掉，配置里还留着「\(back)」" : "地址没写进去（读回来是「\(back)」）"
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 四段点分十进制，每段 0–255。
    private func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.count <= 3, let value = Int(part) else { return false }
            return value >= 0 && value <= 255
        }
    }

    /// 清掉离线的客户端记录（官方 App 客户端列表右上角那个「清除离线客户端」）。
    /// 只删 `gl-clients` 的历史记录，不动任何配置、也不影响在线设备。
    @discardableResult
    func clearOfflineClients() async -> String? {
        guard connected else { return "还没连上路由器" }
        let before = network.offlineClients.count
        let lines = [
            "echo @@BEFORE; ubus call gl-clients list 2>/dev/null | jsonfilter -e '@.clients.*.online' 2>/dev/null | grep -c false",
            "ubus -t 8 call gl-clients remove_offline >/dev/null 2>&1; echo @@RM $?",
            "ubus -t 8 call gl-clients sync >/dev/null 2>&1",
            "sleep 1",
            "echo @@AFTER; ubus call gl-clients list 2>/dev/null | jsonfilter -e '@.clients.*.online' 2>/dev/null | grep -c false",
            "echo @@DONE ok"
        ]
        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 45))
            guard (sections["DONE"] ?? "").contains("ok") else { return "路由器没有回应" }
            let after = Int(firstLine(sections["AFTER"])) ?? 0
            guard after < before else { return "离线记录没清掉（还剩 \(after) 条）" }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 删掉**一条**离线设备的记录（v3.2.7。用户 2026-11-18：「设备模块能够单独删除
    /// 某条离线记录，而不是现在只能点最下面的清除按钮」）。
    ///
    /// **官方没有现成的口子**：`ubus -v list gl-clients` 只有 list / sync / remove_offline /
    /// clean_traffic / modify_cache_offline / notify / status / get_speed / get_wan_speed。
    /// `modify_cache_offline` 在真机上拿真离线 MAC 试过 mac_list / deleted / clients / mac
    /// 四种参数形状，列表一条都没少——它不是按 MAC 删记录的口子（更像是内部同步标记用的）。
    ///
    /// 真机上逐层试出来能用的路径是**三处一起**（2026-11-18 全部验证过）：
    ///   1. `/etc/oui-tertf/client.db` 的 `client` 表（SQLite，mac 是主键）——记录本体；
    ///   2. `/tmp/dhcp.leases` 里那一行——**只删 DB 记录会复活**：`gl_clients_update`
    ///      把租约表里的 MAC 也当「见过的设备」，重启后又建回列表（实测只删 DB →
    ///      kill 服务 → 它照样在 list 里，DB 里却没有）；
    ///   3. `kill -9` 掉 `gl_clients_update`，procd 自动拉起，启动时重读 DB 与租约。
    /// 三件一起做完，list 里立刻消失，70 秒后也没回来。
    ///
    /// **别用 `/etc/init.d/gl_clients restart`**：它的 `stop_service` 会先
    /// `ubus call gl-clients sync` 把内存写回 DB，刚删的那条会跟着回去。
    ///
    /// 只允许删离线设备：在线的那台删了也会被下一轮扫描立刻重建，不如不给按。
    @discardableResult
    func deleteOfflineClient(mac: String) async -> String? {
        guard connected else { return "还没连上路由器" }
        let target = mac.uppercased()
        guard target.count == 17, target.filter({ $0 == ":" }).count == 5 else {
            return "这台设备没有可用的 MAC"
        }
        guard let client = network.clients.first(where: { $0.mac.uppercased() == target }) else {
            return "列表里已经找不到这台设备"
        }
        guard !client.online else { return "这台设备正在线，它的记录删不掉（下一轮扫描又会写回来）" }

        let db = "/etc/oui-tertf/client.db"
        let lines = [
            "sqlite3 \(db) \"DELETE FROM client WHERE mac='\(target)'\" 2>/dev/null",
            // 租约行形如 `1795038874 26:c6:43:6d:6e:31 192.168.8.139 * 01:26:...`，第 2 列是 MAC。
            // 过滤完用 `cat` **写回同一个 inode**：`sed -i` 会换 inode，dnsmasq 手里那个
            // 文件描述符就指向被删掉的旧文件了。
            "if [ -f /tmp/dhcp.leases ]; then awk -v m=\(shQuote(target.lowercased())) 'tolower($2)!=m' /tmp/dhcp.leases > /tmp/.gl-lease; cat /tmp/.gl-lease > /tmp/dhcp.leases; rm -f /tmp/.gl-lease; fi",
            "P=$(ps w 2>/dev/null | grep gl_clients_update | grep -v grep | awk '{print $1}')",
            "[ -n \"$P\" ] && kill -9 $P",
            "sleep 4",
            // kill 没落地（或这台固件没有 `ps w`）时补一次手动启动。
            "ps w 2>/dev/null | grep -q gl_clients_update || /etc/init.d/gl_clients start >/dev/null 2>&1",
            "sleep 1",
            "echo @@LEFT; sqlite3 \(db) \"select count(*) from client where mac='\(target)'\" 2>/dev/null",
            "echo @@PID; ps w 2>/dev/null | grep gl_clients_update | grep -v grep | awk '{print $1}'"
        ]
        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 45))
            let left = Int(firstLine(sections["LEFT"])) ?? -1
            if left != 0 { return "记录没删掉（库里还剩 \(left) 行）" }
            if firstLine(sections["PID"]).isEmpty {
                return "记录已删，但客户端服务没起来；重启路由器就恢复"
            }
            return nil
        } catch {
            return describe(error)
        }
    }

    /// 重新连接出口。中继先让 repeater 重连一次，再重启 netifd 接口把地址要回来。
    /// 断网几十秒是正常的（中继要重新握手），界面会等这里跑完再刷新。
    @discardableResult
    func reconnectUplink() async -> String? {
        guard connected else { return "还没连上路由器" }
        let iface = network.uplinkInterface
        let lines = [
            iface == "wwan" ? "ubus -t 10 call repeater reload >/dev/null 2>&1" : "true",
            "ifdown \(iface) >/dev/null 2>&1",
            "sleep 1",
            "ifup \(iface) >/dev/null 2>&1",
            "sleep 4",
            "echo @@ROUTE; ip route 2>/dev/null | grep -c '^default'",
            "echo @@DONE ok"
        ]
        do {
            let sections = parseSections(try await execute(lines.joined(separator: "; "), timeout: 60))
            guard (sections["DONE"] ?? "").contains("ok") else { return "路由器没有回应" }
            if (Int(firstLine(sections["ROUTE"])) ?? 0) == 0 {
                return "已重连，但还没有默认路由——上级 Wi-Fi 或网线可能没准备好"
            }
            return nil
        } catch {
            return describe(error)
        }
    }


    /// UCI 的 `band`：`2g` / `5g` / `6g`（个别固件写 `2.4g`）。
    private func bandLabel(_ code: String) -> String {
        let value = code.trimmingCharacters(in: .whitespaces).lowercased()
        // HaLow：`s1g`（官方界面叫 Sub-1 GHz）。4.11.0 固件挂上 HaLow 外挂才会有这个值，
        // 认成 `S1G` 之后排序自然落在 2.4 / 5 / 6 后面，拓扑那两片叶子不受影响。
        if value == "s1g" || value == "1g" { return "S1G" }
        if value.hasPrefix("6") { return "6" }
        if value.hasPrefix("5") { return "5" }
        if value.hasPrefix("2") { return "2.4" }
        return ""
    }

    private func defaultIfname(for band: String) -> String {
        switch band {
        case "6": return "rax0"
        case "5": return "rai0"
        case "2.4": return "ra0"
        default: return ""
        }
    }

    /// `EHT160` → `160`，`HT40` → `40`。只取尾部数字，前缀是什么制式不影响显示。
    private func widthDigits(_ text: String) -> String {
        let token = text.trimmingCharacters(in: .whitespaces)
            .split(separator: " ").first.map(String.init) ?? ""
        var digits = ""
        for character in token.reversed() {
            guard character.isNumber else { break }
            digits = String(character) + digits
        }
        return digits
    }

    /// `uci show` 的输出 → 字典。值是单引号包起来的，去掉两端引号。
    ///
    /// 只按 `=` 切一刀、只认单行：这一页要的字段（ipaddr / netmask / start / limit /
    /// ssid / channel）都是短值，不会出现 OpenClash 那种多行 value。
    private func uciValues(_ text: String?) -> [String: String] {
        guard let text else { return [:] }
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<separator]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    /// OpenClash 指标：/traffic 和 /connections 可能只成功一个，哪段有就更新哪段，
    /// 缺的部分保持上一次的值，不会因为一次失败就把数字清成 0。
    private func applyMetrics(_ sections: [String: String]) {
        var value = ocMetrics
        var reachable = false
        let now = Date()

        var gotConnectionTotal = false
        if let data = json(sections["CONN"]) {
            value.uploadTotal = UInt64(number(data["uploadTotal"]) ?? 0)
            value.downloadTotal = UInt64(number(data["downloadTotal"]) ?? 0)
            if let rows = data["connections"] as? [[String: Any]] {
                value.connections = rows.count
            }
            gotConnectionTotal = true
            reachable = true
        }

        var gotTraffic = false
        if let data = json(sections["TRAFFIC"]),
           let up = number(data["up"]), let down = number(data["down"]) {
            value.upload = up
            value.download = down
            gotTraffic = true
            reachable = true
        }

        // /traffic 是每秒一行的流式接口，部分固件上 curl/wget 会被砍断、或干脆没有这个接口。
        // 这时用 /connections 的累计值做差补一个速度，界面至少还在动，
        // 而不是永远停在 0（连接关闭时累计值会回落，负数按 0 处理）。
        if !gotTraffic, gotConnectionTotal {
            if let lastUp = lastOcUploadTotal, let lastDown = lastOcDownloadTotal,
               let lastDate = lastOcTotalDate {
                let elapsed = now.timeIntervalSince(lastDate)
                if elapsed >= 0.5, elapsed <= 30 {
                    value.upload = Double(value.uploadTotal > lastUp
                                          ? value.uploadTotal - lastUp : 0) / elapsed
                    value.download = Double(value.downloadTotal > lastDown
                                            ? value.downloadTotal - lastDown : 0) / elapsed
                }
            }
        }
        if gotConnectionTotal {
            lastOcUploadTotal = value.uploadTotal
            lastOcDownloadTotal = value.downloadTotal
            lastOcTotalDate = now
        }

        if let status = sections["OCSTATUS"] {
            let memory = parseVmRSS(status)
            if memory > 0 { value.memory = memory }
        }
        if sections["OCSTAT"] != nil, sections["SYSTAT"] != nil {
            updateCoreCPU(sections, into: &value)
        }
        // 负载取 5 分钟均值除以核数，跟指标同一条命令取回来，不额外 fork。
        let load = firstLine(sections["LOADAVG"])
            .split(separator: " ")
            .compactMap { Double($0) }
        if load.count >= 2 {
            let cores = max(1, Double(routerInfo.cpuCores > 0 ? routerInfo.cpuCores : 1))
            value.load = max(0, load[1] / cores * 100)
        }
        value.apiReachable = reachable
        if value != ocMetrics { ocMetrics = value }
        if !ocMetricsLoaded { ocMetricsLoaded = true }
        // 只在换边时写（见 `ocPanelReachable` 的注释）：面板卡读的是这一个 bool，
        // 不是每 2 秒都在变的 `ocMetrics`。
        if ocPanelReachable != reachable { ocPanelReachable = reachable }
    }

    /// JSONSerialization 出来的数字都是 NSNumber，统一走这里取，整数也能取到。
    private func number(_ any: Any?) -> Double? {
        if let value = any as? NSNumber { return value.doubleValue }
        if let value = any as? Double { return value }
        return nil
    }
    func refreshInfo() async {
        do {
            let sections = parseSections(try await execute(infoCommand))
            var value = RouterInfo()
            value.model = firstLine(sections["MODEL"])
            value.hostname = firstLine(sections["HOST"])
            value.kernel = firstLine(sections["KERNEL"])
            value.architecture = firstLine(sections["ARCH"])
            // 核数在路由器上数好再传上来，省得把 /proc/cpuinfo 整段搬过来再逐行扫。
            value.cpuCores = Int(firstLine(sections["CPUCORES"])) ?? 0
            let glVer = firstLine(sections["GLVER"])
            if !glVer.isEmpty {
                value.firmware = glVer.lowercased().hasPrefix("gl.inet") ? glVer : "GL.iNet \(glVer)"
            } else {
                value.firmware = parseRelease(sections["RELEASE"] ?? "")
            }
            if value != routerInfo { routerInfo = value }
            let nextDpiSupported = (firstLine(sections["DPI"]) == "1")
            let nextDpiEnabled = (firstLine(sections["DPIEN"]) == "1")
            if nextDpiSupported != dpiSupported { dpiSupported = nextDpiSupported }
            if nextDpiEnabled != dpiEnabled { dpiEnabled = nextDpiEnabled }
            // 命令执行成功且返回了段数据就算问过（极简固件即使缺某些字段也不卡死骨架）。
            if !infoLoaded, (!sections.isEmpty || !value.model.isEmpty || !value.hostname.isEmpty || !value.kernel.isEmpty) {
                infoLoaded = true
            }
            // 名称留空的连接靠这个标题，采到就存下来。
            rememberHostname(value.hostname)
            let wan = parseWanDevice(sections["ROUTE"] ?? "")
            if !wan.isEmpty { stats.wanDevice = wan }
        } catch {
            // 静态信息拿不到就先不显示，别把连接状态改成错误
        }
    }

    @ObservationIgnored private var directPanelProbeTask: Task<Void, Never>?

    /// 极速直连探测控制面板 REST API（不占用 SSH 串行队列，局域网 ~15ms 即返回），
    /// 让刚打开代理页时控制面板徽标立刻变为「可打开」，不必干等 SSH 轮询排到 `clashMetrics`。
    func probeOpenClashPanelDirect(port: Int? = nil, secret: String? = nil) {
        guard connected, let host = currentProfile?.host, !host.isEmpty else { return }
        guard !ocPanelReachable else { return }
        let targetPort = (port ?? openClash.panelPort) > 0 ? (port ?? openClash.panelPort) : 9090
        let targetSecret = secret ?? openClash.secret
        directPanelProbeTask?.cancel()
        directPanelProbeTask = Task {
            var comps = URLComponents()
            comps.scheme = "http"
            comps.host = host
            comps.port = targetPort
            comps.path = "/version"
            guard let url = comps.url else { return }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2.0)
            req.httpMethod = "GET"
            if !targetSecret.isEmpty {
                req.setValue("Bearer \(targetSecret)", forHTTPHeaderField: "Authorization")
            }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 2.0
            cfg.timeoutIntervalForResource = 2.5
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }
            guard let (_, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !Task.isCancelled else { return }
            if openClash.running, !ocPanelReachable {
                ocPanelReachable = true
            }
        }
    }

    func refreshOpenClash() async {
        do {
            let sections = parseSections(try await execute(command(for: [.clashState])))
            let info = parseOpenClashInfo(sections, current: openClash)
            if info != openClash { openClash = info }
        } catch {
            presentError(describe(error))
        }
    }

    func startOpenClash() async {
        if openClash.running {
            clearError()
            status = "OpenClash 已启动"
            return
        }
        await runOpenClashActionWithLog(
            body: "uci -q set openclash.config.enable='1'; uci -q commit openclash; /etc/init.d/openclash start",
            title: "启动 OpenClash",
            subtitle: currentConfigName.isEmpty ? "正在启动代理内核" : "配置：\(currentConfigName)",
            startLine: "开始启动 OpenClash 服务…",
            successSummary: "OpenClash 启动完成",
            waitForStartFinish: true
        )
    }

    func stopOpenClash() async {
        if !openClash.running {
            clearError()
            status = "OpenClash 已关闭"
            return
        }
        await runOpenClashActionWithLog(
            body: "uci -q set openclash.config.enable='0'; uci -q commit openclash; /etc/init.d/openclash stop",
            title: "关闭 OpenClash",
            subtitle: "正在停止代理内核与规则",
            startLine: "开始停止 OpenClash 服务…",
            successSummary: "OpenClash 已安全关闭",
            waitForStartFinish: false
        )
    }

    func restartOpenClash() async {
        await runOpenClashActionWithLog(
            body: "uci -q set openclash.config.enable='1'; uci -q commit openclash; /etc/init.d/openclash restart",
            title: "重启 OpenClash",
            subtitle: currentConfigName.isEmpty ? "正在重新加载内核与规则" : "配置：\(currentConfigName)",
            startLine: "开始重启 OpenClash 服务…",
            successSummary: "OpenClash 重启完成",
            waitForStartFinish: true
        )
    }

    func switchMode(_ mode: String) async {
        let label: String = switch mode {
        case "rule": "规则模式"
        case "global": "全局模式"
        case "direct": "直连模式"
        default: mode
        }
        await runOpenClashActionWithLog(
            body: "uci -q set openclash.config.proxy_mode='\(mode)'; uci -q set 'openclash.@overwrite[0].proxy_mode'='\(mode)'; uci -q commit openclash; /etc/init.d/openclash restart",
            title: "切换代理模式",
            subtitle: "目标模式：\(label)",
            startLine: "写入代理模式【\(label)】并重启 OpenClash…",
            successSummary: "已切换至\(label)",
            waitForStartFinish: true
        )
    }

    func switchConfig(_ name: String) async {
        guard !name.isEmpty, !name.contains("'") else { return }
        await runOpenClashActionWithLog(
            body: "uci -q set openclash.config.config_path='/etc/openclash/config/\(name)'; uci -q set openclash.config.enable='1'; uci -q commit openclash; /etc/init.d/openclash restart",
            title: "切换配置文件",
            subtitle: name,
            startLine: "切换配置文件为【\(name)】并重启 OpenClash…",
            successSummary: "已切换配置【\(name)】",
            waitForStartFinish: true
        )
    }

    // MARK: - 订阅

    /// 正在跑的那份配置文件名（`吹雪云.yaml`）。判断「更新会不会重启内核」要用它。
    var currentConfigName: String {
        openClash.config.isEmpty ? "" : (openClash.config as NSString).lastPathComponent
    }

    /// 订阅名不能重复：重名会写到同一个 yaml 上，互相覆盖。
    func subscriptionNameTaken(_ name: String, excluding id: String?) -> Bool {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        return subscriptions.contains {
            $0.id != id && $0.name.caseInsensitiveCompare(target) == .orderedSame
        }
    }

    func loadSubscriptions(silent: Bool = false) async {
        guard connected else { return }
        do {
            let sections = parseSections(try await execute(subscriptionsCommand))
            guard sections["OCSUBS"] != nil else { return }
            var parsed = parseSubscriptions(sections["OCSUBS"] ?? "")
            // 还没落盘的开关改动优先：读回来是旧值就按用户点的那个走，
            // 读回来跟他点的一致说明路由器已经替我们保存好了，这才放手。
            var confirmed: [String] = []
            for (id, on) in pendingEnabled {
                guard let index = parsed.firstIndex(where: { $0.id == id }) else { continue }
                if parsed[index].enabled == on {
                    confirmed.append(id)
                } else {
                    parsed[index].enabled = on
                }
            }
            for id in confirmed { pendingEnabled[id] = nil }
            // 重造的数组没有 usage，从缓存补回来（见 `subUsageCache` 的注释）。
            for index in parsed.indices {
                parsed[index].usage = subUsageCache[parsed[index].name]
            }
            subscriptions = parsed
            subsLoaded = true
        } catch {
            if !silent { presentError(describe(error)) }
        }
    }

    /// 读每条订阅的流量与到期。
    ///
    /// 走的路子和 OpenClash 网页后台完全一样（`fetch_sub_info`）：对所有启用的订阅
    /// **并发**跑 `curl -sLI -X GET`，只取响应头里的 `subscription-userinfo` 那一行。
    /// 串行跑四条就是三十秒，所以命令里每条都挂 `&`，最后 `wait`。
    /// 请求从路由器发出（不是手机），机场看到的是路由器的出口 IP，和更新订阅时一致。
    /// 当前配置文件对应的那条订阅。
    ///
    /// OpenClash 的约定是「订阅名 = 产物文件名」（`/etc/openclash/config/<name>.yaml`），
    /// 所以拿 `oc.config` 的 basename 去掉扩展名去比订阅名就能对上。
    /// 配置文件也可能是手动放的（不来自任何订阅），那时返回 nil，卡片上就不显示流量。
    var currentConfigSubscription: ProxySubscription? {
        let file = (openClash.config as NSString).lastPathComponent
        guard !file.isEmpty, !openClash.config.isEmpty else { return nil }
        let stem = (file as NSString).deletingPathExtension
        // 去扩展名后直接比；再给一层「忽略大小写与首尾空白」的宽匹配——
        // 有人订阅名写成 `Aurora Sub`、文件却叫 `aurora sub.yaml`，严格比会匹配不上，
        // 那卡片就永远是空的，还看不出是为什么。
        func normalize(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let target = normalize(stem)
        return subscriptions.first { normalize($0.name) == target }
            ?? subscriptions.first { normalize($0.name) == normalize(file) }
    }

    /// 读**当前配置文件那一条**订阅的流量与到期（v2.4.21）。
    ///
    /// 不再遍历所有订阅：五条订阅就是五次对外请求，而卡片上只展示当前在用的那条，
    /// 其余四条纯属白打机场接口（还慢）。要全部刷新就把当前配置切过去。
    ///
    /// 走的路子和 OpenClash 网页后台一样（`fetch_sub_info`）：只取响应头里的
    /// `subscription-userinfo`。请求从路由器发出，机场看到的出口 IP 与更新订阅时一致。
    func loadSubscriptionUsages(force: Bool = false) async {
        guard connected, !subUsageLoading else { return }
        // 进页面时 `oc.config` 可能还没读回来（OpenClash 探针是异步的），
        // 这时候按名字匹配会得到 nil，等于静默不拉。补一次探针再匹配。
        if openClash.config.isEmpty { await runOpenClashProbe() }
        guard let sub = currentConfigSubscription else {
            subUsageError = "当前配置不是来自订阅"
            return
        }
        if !force, let last = subUsageFetchedAt, Date().timeIntervalSince(last) < 30,
           sub.usage != nil {
            return
        }
        subUsageLoading = true
        subUsageAttemptAt = Date()
        subUsageError = nil
        defer { subUsageLoading = false }
        do {
            let output = try await execute(subscriptionUsageCommand(sub), timeout: 45)
            var header: String?
            var diag = ""
            for raw in output.split(separator: "\n") {
                if raw.hasPrefix("D|") { diag = String(raw.dropFirst(2)); continue }
                // 订阅名里可能有 `|`，所以从**最后**一个分隔符切开。
                guard raw.hasPrefix("U|"), let bar = raw.lastIndex(of: "|") else { continue }
                let body = String(raw[raw.index(after: bar)...])
                if !body.isEmpty { header = body }
            }
            guard let header, let usage = SubscriptionUsage(header: header) else {
                // 明确说清是「没拿到这一行」，而不是静默留白——上一版就是静默，
                // 结果谁也不知道是机场没给、还是命令压根没跑起来。
                subUsageError = diag.isEmpty ? "订阅没有返回流量信息" : diag
                return
            }
            subUsageCache[sub.name] = usage
            var updated = subscriptions
            for index in updated.indices where updated[index].name == sub.name {
                updated[index].usage = usage
            }
            subscriptions = updated
            subUsageFetchedAt = Date()
            subUsageAt = Date()
            // 落盘一份（键是配置文件名全名）。下次冷启动第一帧就有数字可画，
            // 不用再盯着「正在读取流量…」等 SSH 往返。
            if !openClash.config.isEmpty {
                rememberUsage(usage, configFile: (openClash.config as NSString).lastPathComponent)
            }
        } catch {
            subUsageError = "读取超时，点刷新重试"
        }
    }

    /// 单独刷新某一条订阅的流量与到期（供订阅源页按需调用）。
    @discardableResult
    func loadUsage(for sub: ProxySubscription) async -> String? {
        guard connected else { return "还没连上路由器" }
        do {
            let output = try await execute(subscriptionUsageCommand(sub), timeout: 45)
            var header: String?
            var diag = ""
            for raw in output.split(separator: "\n") {
                if raw.hasPrefix("D|") { diag = String(raw.dropFirst(2)); continue }
                guard raw.hasPrefix("U|"), let bar = raw.lastIndex(of: "|") else { continue }
                let body = String(raw[raw.index(after: bar)...])
                if !body.isEmpty { header = body }
            }
            guard let header, let usage = SubscriptionUsage(header: header) else {
                return diag.isEmpty ? "订阅没有返回流量信息" : diag
            }
            subUsageCache[sub.name] = usage
            var updated = subscriptions
            for index in updated.indices where updated[index].id == sub.id || updated[index].name == sub.name {
                updated[index].usage = usage
            }
            subscriptions = updated
            if !openClash.config.isEmpty,
               sub.name.caseInsensitiveCompare((currentConfigName as NSString).deletingPathExtension) == .orderedSame {
                rememberUsage(usage, configFile: currentConfigName)
            }
            return nil
        } catch {
            return "读取超时，请重试"
        }
    }

    // MARK: - 流量缓存（v2.4.25）

    /// 冷启动第一屏要画的那份流量：从落盘缓存按**配置文件名**取。
    ///
    /// 超过 7 天的不画——换过套餐、月度重置过的旧数字比空白更误导人。
    var cachedConfigUsage: SubscriptionUsage? {
        guard let key = cachedConfigKey, let stored = usageSnapshots[key] else { return nil }
        guard Date().timeIntervalSince1970 - stored.savedAt < 7 * 86_400 else { return nil }
        return stored.usage
    }

    /// 缓存键：优先用刚探测到的 `oc.config`，还没探测到就退回上次成功时记下的文件名。
    private var cachedConfigKey: String? {
        let file = (openClash.config as NSString).lastPathComponent
        if !file.isEmpty { return Self.usageKey(file) }
        return lastConfigFileName.map(Self.usageKey)
    }

    /// 卡片上该画什么：真实数据优先，没有就顶一份落盘缓存。
    ///
    /// `subsLoaded` 这个分支是必要的：订阅列表已经读回来却匹配不到订阅，说明当前配置是
    /// 手动放进 `/etc/openclash/config` 的 yaml——这时候不能拿缓存冒充订阅数据
    /// （哪怕文件名恰好和某条历史订阅一样）。而列表还没读回来时必须用缓存，
    /// 因为「还没读」和「没有订阅」是两件完全不同的事。
    var configDisplayUsage: SubscriptionUsage? {
        if let sub = currentConfigSubscription {
            return sub.usage ?? cachedConfigUsage
        }
        return subsLoaded ? nil : cachedConfigUsage
    }

    /// 订阅列表某一行的流量：真实数据优先；当前正在用的那条，数据还没回来时用缓存顶上。
    ///
    /// 只可能命中当前这条——缓存的键是配置文件名，别的订阅对不上。
    func displayUsage(for sub: ProxySubscription) -> SubscriptionUsage? {
        if let usage = sub.usage { return usage }
        guard sub.name == currentConfigSubscription?.name else { return nil }
        return cachedConfigUsage
    }

    /// 写一份落盘快照。键用配置文件名全名，和 `cachedConfigKey` 严格对齐。
    private func rememberUsage(_ usage: SubscriptionUsage, configFile: String) {
        guard !configFile.isEmpty else { return }
        usageSnapshots[Self.usageKey(configFile)] = StoredUsage(usage)
        // 只留最近 12 条：换掉的旧配置留着没用，也别在 UserDefaults 里堆垃圾。
        if usageSnapshots.count > 12 {
            let keep = usageSnapshots.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(12)
            usageSnapshots = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        lastConfigFileName = configFile
        UserDefaults.standard.set(configFile, forKey: Self.lastConfigKey)
        Self.saveUsageSnapshots(usageSnapshots)
    }

    private static let usageStoreKey = "oc.usage.snapshots.v1"
    private static let lastConfigKey = "oc.usage.lastConfig.v1"

    private static func usageKey(_ file: String) -> String {
        file.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func loadUsageSnapshots() -> [String: StoredUsage] {
        guard let data = UserDefaults.standard.data(forKey: usageStoreKey),
              let decoded = try? JSONDecoder().decode([String: StoredUsage].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func saveUsageSnapshots(_ value: [String: StoredUsage]) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: usageStoreKey)
    }

    private static func loadLastConfigName() -> String? {
        UserDefaults.standard.string(forKey: lastConfigKey)
    }

    /// 自动拉流量的统一入口：**先让界面把缓存画出来，2 秒后再去问机场**（v2.4.25）。
    ///
    /// 为什么不在页面一出现就拉：冷启动那一拍订阅列表、OpenClash 探针、指标采集全挤在
    /// 同一条 SSH 通道上，抢在前面拉流量只会让第一屏更晚出来。晚 2 秒既能先画出落盘缓存，
    /// 也避开连接刚建好时那阵忙。多次调用只保留最后一次（取消重排），不会叠成两次请求。
    func scheduleAutoLoadSubscriptionUsage(delay: TimeInterval = 2) {
        // 手上没有缓存可画时（第一次装、或者刚换了一条配置），没必要再等满 2 秒——
        // 那 2 秒本来就是留给第一屏把缓存画出来的。等下去只会让人对着
        // 「还没读到」多盯两秒。
        let effective = configDisplayUsage == nil ? min(delay, 0.4) : delay
        usageAutoTask?.cancel()
        usageAutoTask = Task { [effective] in
            if effective > 0 {
                try? await Task.sleep(nanoseconds: UInt64(effective * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await self.autoLoadSubscriptionUsage()
        }
    }

    /// 进代理页 / 刚连上时**自动**拉一次当前订阅的流量（v2.4.22）。
    ///
    /// 以前只有卡片右上角那颗刷新钮能拉，用户每次开 App 都得先点一下才有数字。
    /// 这里把「点一下」省掉，但不敢每次都打机场接口（那是对外请求）：
    /// 一分钟内已经问过——无论成败——就直接返回，用户来回切页不会变成连打机场。
    /// 冷启动时 `subUsageAttemptAt` 是空的，所以第一次进页面一定会拉一次。
    ///
    /// 三种情况直接跳过：没连上（连接成功那一拍会再调一次）、正在连、正在拉。
    func autoLoadSubscriptionUsage() async {
        guard connected, !connecting, !subUsageLoading, !subUsageRefreshing else { return }
        if let last = subUsageAttemptAt, Date().timeIntervalSince(last) < 60 { return }
        // 配置还没读回来就匹配不到订阅，补一次探针。
        if openClash.config.isEmpty { await runOpenClashProbe() }
        if subscriptions.isEmpty { await loadSubscriptions(silent: true) }
        // 手动丢进 `/etc/openclash/config` 的 yaml 没有订阅可问，别去猜。
        // 这里只在有订阅可匹配时继续，省得把「不是来自订阅」写成一条错误挂到卡片上。
        guard currentConfigSubscription != nil else { return }
        await loadSubscriptionUsages()
    }

    /// 卡片上那个刷新钮：重读配置（必要时）与订阅列表，再拉当前这条的流量。
    ///
    /// 顺序不能反——`oc.config` 可能刚被换过，先拉流量会拉到上一条订阅头上。
    ///
    /// v2.4.23 三处提速 / 防连点：
    /// ① **一进来就置 `subUsageRefreshing`**，界面立刻转圈，不用等探针跑完；
    /// ② 已有 `oc.config` 时不再探一次状态（一次 SSH 往返，少说几百毫秒），
    ///    只有配置为空才补探针——切换配置那条路自己会把 `oc.config` 刷新好；
    /// ③ 订阅列表已经读过就不再重读（它只影响名字匹配，不影响地址）。
    ///    常见路径因此只剩一条命令：那条 curl。剩下的时间基本全是机场响应。
    func refreshCurrentSubscriptionUsage() async {
        guard connected, !subUsageRefreshing else { return }
        subUsageRefreshing = true
        defer { subUsageRefreshing = false }
        if openClash.config.isEmpty { await runOpenClashProbe() }
        if subscriptions.isEmpty { await loadSubscriptions(silent: true) }
        await loadSubscriptionUsages(force: true)
    }

    /// 切换配置文件之后：重读状态（拿到新的 `oc.config`）→ 只拉新那条的流量。
    ///
    /// 用户切完订阅看到的第一眼就是配置卡，流量还挂着上一条的数字会很怪；
    /// 这里不等节流，切一次就拉一次（切换本身是低频动作，一次请求不算多）。
    ///
    /// 必须**先** `refreshOpenClash()`：`oc.config` 不更新，匹配到的还是上一条订阅。
    func switchConfigAndRefreshUsage(_ name: String) async {
        await switchConfig(name)
        await refreshOpenClash()
        await loadSubscriptionUsages(force: true)
    }

    /// 抓这条订阅的 `subscription-userinfo`。
    ///
    /// 五道保险，都是踩出来的：
    /// ① `curl -I` 先行（只读响应头，最省流量），没拿到就用 **GET + `-D -` + `-o /dev/null`**
    ///    再要一次——不少机场/CDN 对 HEAD 不回头，`-I` 永远拿不到这个头，这是 v2.4.20
    ///    「读不到流量」最可能的一条原因。
    /// ② 两种 UA 都试：`clash-verge` 拿不到就换 `Quantumultx`（OpenClash 的 `fetch_sub_info`
    ///    同样是「非 200 换 Quantumultx 重试」）。
    /// ③ 没 curl 的固件退到 `wget -S`（busybox wget 把响应头打在 stderr，`2>&1` 混回来）。
    /// ④ 全部失败时打一行 `D|` 说明卡在哪一步，界面直接显示，不用再猜。
    /// ⑤ `printf` 而不是 `echo "U|$name|$h"`：名字里有空格 / 中文时，引号拼在双引号里
    ///    会把引号本身也打出来，`printf` 按参数分开引用才稳。
    func subscriptionUsageCommand(_ sub: ProxySubscription) -> String {
        guard let url = sub.lines.first else {
            return lowPriority("echo \"D|这条订阅没有地址\"")
        }
        let agent = sub.ua.isEmpty ? "clash-verge/v2.4.5" : sub.ua
        return lowPriority("""
        echo @@OCUSAGE
        command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || { echo "D|路由器上没有 curl / wget"; exit 0; }
        subinfo() {
          if command -v curl >/dev/null 2>&1; then
            curl -sLI -X GET -m 6 -H "User-Agent: $2" "$1" 2>/dev/null
          else
            wget -q -S -O /dev/null --header="User-Agent: $2" --timeout=6 "$1" 2>&1
          fi
        }
        subbody() {
          if command -v curl >/dev/null 2>&1; then
            curl -sL -m 10 -D - -o /dev/null -H "User-Agent: $2" "$1" 2>/dev/null
          fi
        }
        URL=\(shQuote(url))
        UA=\(shQuote(agent))
        h=$(subinfo "$URL" "$UA" | grep -i 'subscription-userinfo' | head -1)
        [ -z "$h" ] && h=$(subbody "$URL" "$UA" | grep -i 'subscription-userinfo' | head -1)
        [ -z "$h" ] && h=$(subinfo "$URL" 'Quantumultx' | grep -i 'subscription-userinfo' | head -1)
        [ -z "$h" ] && h=$(subbody "$URL" 'Quantumultx' | grep -i 'subscription-userinfo' | head -1)
        if [ -z "$h" ]; then echo "D|订阅没有返回 subscription-userinfo"; exit 0; fi
        printf 'U|%s|%s\n' \(shQuote(sub.name)) "$h"
        """)
    }

    /// 新增（`id == nil`）或修改一条订阅。写成功就返回**重新读回来的那一条**
    /// （新段名由 `uci add` 生成，调用方拿不到），失败返回 nil。
    ///
    /// 早先这里返回 Bool，调用方只能拿旧 id 去列表里翻，翻不到就静默 `return`；
    /// 现在直接把结果递回去，不给「点了没反应」留口子。
    func saveSubscription(id: String?, name: String, address: String,
                          ua: String, enabled: Bool,
                          keywords: [String], excludeKeywords: [String],
                          defaultExcludeKeywords: [String] = []) async -> ProxySubscription? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedLines = address.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let body = cleanedLines.joined(separator: "\n")
        guard !trimmed.isEmpty, !body.isEmpty else {
            presentError("名称和订阅地址都不能为空")
            return nil
        }
        let agent = ua.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let output = try await execute(subscriptionSaveCommand(
                id: id, name: trimmed, address: body,
                ua: agent.isEmpty ? "clash-verge/v2.4.5" : agent,
                enabled: enabled,
                keywords: keywords, excludeKeywords: excludeKeywords,
                defaultExcludeKeywords: defaultExcludeKeywords
            ))
            guard output.contains("saved") else {
                presentError("写入订阅失败，请确认路由器上装了 OpenClash")
                return nil
            }
            await loadSubscriptions(silent: true)
            if let id, let hit = subscriptions.first(where: { $0.id == id }) { return hit }
            return subscriptions.first { $0.name == trimmed }
        } catch {
            presentError(describe(error))
            return nil
        }
    }

    /// 删除路由器上的一个配置文件（`/etc/openclash/config/xxx.yaml`）。
    ///
    /// 和删订阅是两条独立的路：订阅段删掉之后 yaml 还留着，想重新拉一份又怕
    /// 旧文件里的节点混进来，就得能单独把它清掉。删的正好是当前在用的那份时
    /// 会一并清掉 `config_path`，否则 OpenClash 重启会找不到文件。
    func deleteConfigFile(_ name: String) async {
        guard connected else { return }
        let wasActive = name == currentConfigName
        do {
            let output = try await execute(configDeleteCommand(name))
            guard output.contains("deleted") else {
                presentError("删除「\(name)」失败，确认路由器上这个文件有写权限")
                return
            }
            await refreshOpenClash()
            notice = Notice(
                kind: .ok,
                title: "已删除「\(name)」",
                detail: wasActive
                    ? "它正是当前在用的配置，已把 OpenClash 的配置指针清空，去「配置文件」里重新选一份。"
                    : "路由器上的配置文件已经删掉，订阅条目没动。"
            )
        } catch {
            presentError(describe(error))
        }
    }

    /// 删除订阅。只删 UCI 段，**不删**已下载的配置文件——
    /// 那份 yaml 可能正是当前在跑的配置，删掉会让 OpenClash 起不来。
    func deleteSubscription(_ sub: ProxySubscription) async {
        guard connected else { return }
        do {
            _ = try await execute(subscriptionDeleteCommand(sub))
            // 同名订阅以后可能再建一条，缓存不能留着旧的流量。
            subUsageCache.removeValue(forKey: sub.name)
            await loadSubscriptions(silent: true)
            notice = Notice(kind: .ok, title: "已删除「\(sub.name)」",
                            detail: "只删了路由器上的订阅条目，已下载的配置文件还在。")
        } catch {
            presentError(describe(error))
        }
    }

    /// 开关只影响「全部更新」是否带上它，不改当前运行状态。
    ///
    /// 顺序很讲究：先动本地数组（开关要跟手），再压一条「待确认」，
    /// 然后才发 UCI。以前只做前两步里的一半，正好撞上异步读列表，
    /// 旧值回来就把开关又拨回去——看着像「关了它自己又开」。
    func setSubscriptionEnabled(_ sub: ProxySubscription, _ enabled: Bool) async {
        guard connected else { return }
        if let index = subscriptions.firstIndex(where: { $0.id == sub.id }) {
            subscriptions[index].enabled = enabled
        }
        pendingEnabled[sub.id] = enabled
        do {
            let output = try await execute(subscriptionEnableCommand(sub, on: enabled))
            guard output.contains("saved") else {
                throw AppError.message("路由器没有确认这次写入")
            }
            // 写完立刻读一次：确认落盘，也顺手把「待确认」放掉。
            await loadSubscriptions(silent: true)
        } catch {
            pendingEnabled[sub.id] = nil
            if let index = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                subscriptions[index].enabled = !enabled
            }
            presentError(describe(error))
        }
    }

    /// 更新订阅：**一条一条地在路由器前台跑** `openclash.sh`，每条都带硬超时。
    ///
    /// v2.3.7 之前是「丢到路由器后台 + 轮询 `/tmp/oc_sub_rc`」。那套有两个死穴，
    /// 正好对上真机上的两个现象：
    ///
    /// 1. 后台进程写完 `rc` 才算结束，可它一旦卡在 `openclash.sh` 内部的 curl 上
    ///    （地址连不通、机场不响应），`rc` 永远不出现 —— 界面就一直转圈；
    /// 2. 后台进程在 SSH 通道关掉后不一定活得下来（dropbear / busybox 没有 nohup 时），
    ///    连日志都留不下，只能看到「更新超时」四个字。
    ///
    /// 现在每条订阅单独一条命令、前台跑完再返回：能拿到脚本的 `exit_code`
    /// （OpenClash 就是用它告诉 LuCI 成功与否）、`/etc/openclash/config/<name>.yaml`
    /// 的新时间戳，以及这次新增的 `/tmp/openclash.log` 原文 —— 失败原因直接摊在红条里。
    /// 代价是这条命令会占着 SSH 通道几十秒（读超时按条放宽到 60 秒）。
    func updateSubscriptions(
        _ targets: [ProxySubscription],
        restart: Bool = false,
        initialLogs: [String] = []
    ) async {
        guard !targets.isEmpty, subsBusy == nil, connected else { return }
        defer { subsBusy = nil }

        let title = targets.count == 1 ? "更新订阅配置" : "批量更新订阅（\(targets.count) 项）"
        let subtitle = targets.count == 1 ? targets[0].name : targets.map(\.name).joined(separator: "、")
        let session = ProxyLogSession(title: title, subtitle: subtitle)
        for line in initialLogs {
            session.appendLocal(line, level: .info)
        }
        proxyLogSession = session
        pushSecondarySuspend()
        defer { popSecondarySuspend() }
        await ensureOpenClashI18nLoaded()

        var finished = 0
        var replaced = 0
        var problems: [String] = []

        for (index, sub) in targets.enumerated() {
            subsBusy = sub.name
            if targets.count > 1 {
                session.subtitle = "(\(index + 1)/\(targets.count)) \(sub.name)"
            }
            do {
                let cmd = streamedSubscriptionDownloadCommand(sub.name)
                let output = try await executeStreaming(cmd, timeout: 75) { rawLine in
                    if rawLine.hasPrefix("@@LOG@@") {
                        let text = String(rawLine.dropFirst(7))
                        Task { @MainActor in
                            session.appendRaw(text)
                        }
                    }
                }
                let result = parseSubscriptionDownload(output)
                if result.ok {
                    finished += 1
                    if !result.noChange { replaced += 1 }
                } else {
                    problems.append("「\(sub.name)」\(result.reason)")
                    session.appendLocal("配置文件【\(sub.name)】更新失败：\(result.reason)", level: .error)
                }
            } catch {
                let msg = describe(error)
                problems.append("「\(sub.name)」\(msg)")
                session.appendLocal("配置文件【\(sub.name)】执行异常：\(msg)", level: .error)
            }
            await loadSubscriptions(silent: true)
        }

        if problems.isEmpty {
            var detail = replaced > 0 ? "配置文件已替换" : "配置没有变化，文件没被替换"
            if restart && replaced > 0 {
                session.appendLocal("当前配置已更新，正在重启 OpenClash 使配置生效…", level: .tip)
                let restartCmd = streamedOpenClashActionCommand(
                    body: "/etc/init.d/openclash restart",
                    maxSeconds: 60,
                    waitForStartFinish: true
                )
                _ = try? await executeStreaming(restartCmd, timeout: 85) { rawLine in
                    if rawLine.hasPrefix("@@LOG@@") {
                        let text = String(rawLine.dropFirst(7))
                        Task { @MainActor in
                            session.appendRaw(text)
                        }
                    }
                }
                detail += "；内核已重启"
            }
            let summary = targets.count == 1
                ? "「\(targets[0].name)」更新完成（\(detail)）"
                : "\(finished) 个订阅更新完成（\(detail)）"
            session.finishSuccess(summary)
        } else {
            let reason = problems.joined(separator: "；")
            session.finishFailure(reason)
            notice = Notice(
                kind: .fail,
                title: targets.count == 1 ? "「\(targets[0].name)」更新失败" : "\(problems.count) 个订阅没更新成功",
                detail: problems.joined(separator: "\n")
            )
        }

        await refreshOpenClash()
        if (restart && replaced > 0) || targets.contains(where: { "\($0.name).yaml" == currentConfigName }) {
            await loadSubscriptionUsages(force: true)
        }
    }

    /// 首次打开代理实时日志时，从路由器拉取一次 OpenClash 官方简体中文 `.lmo` 翻译表并缓存。
    private func ensureOpenClashI18nLoaded() async {
        let host = currentProfile?.host ?? "router"
        guard OpenClashI18nCatalog.shared.needsLoad(for: host) else { return }
        let cmd = "for f in /usr/lib/lua/luci/i18n/openclash.zh-cn.lmo /usr/lib/lua/luci/i18n/openclash.zh_Hans.lmo /usr/lib/lua/luci/i18n/openclash.zh.lmo; do [ -f \"$f\" ] && { cat \"$f\"; break; }; done"
        if let data = try? await executeData(cmd, timeout: 10), data.count >= 24 {
            OpenClashI18nCatalog.shared.load(lmoData: data, for: host)
        }
    }

    /// 启动 / 关闭 / 重启 / 切换模式 / 切换配置统一走实时日志弹窗。
    private func runOpenClashActionWithLog(
        body: String,
        title: String,
        subtitle: String,
        startLine: String,
        successSummary: String,
        waitForStartFinish: Bool = false
    ) async {
        guard connected, !busy else { return }
        busy = true
        pushSecondarySuspend()
        defer {
            busy = false
            popSecondarySuspend()
        }

        let session = ProxyLogSession(title: title, subtitle: subtitle)
        proxyLogSession = session
        await ensureOpenClashI18nLoaded()

        do {
            let cmd = streamedOpenClashActionCommand(
                body: body,
                maxSeconds: 60,
                waitForStartFinish: waitForStartFinish
            )
            let output = try await executeStreaming(cmd, timeout: 85) { rawLine in
                if rawLine.hasPrefix("@@LOG@@") {
                    let text = String(rawLine.dropFirst(7))
                    Task { @MainActor in
                        session.appendRaw(text)
                    }
                }
            }
            let rcLine = output
                .split(separator: "\n")
                .last(where: { $0.hasPrefix("@@DONE@@") })
                .map { String($0.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines) }
            let rc = Int(rcLine ?? "0") ?? 0

            try? await Task.sleep(for: .milliseconds(400))
            await refreshOpenClash()
            status = "已连接"

            if session.lines.isEmpty {
                session.appendLocal(startLine, level: .info)
            }
            if rc == 0 {
                session.finishSuccess(successSummary)
            } else {
                let err = "路由器返回退出码 \(rc)，请检查上方日志"
                session.appendLocal(err, level: .error)
                session.finishFailure(err)
            }
        } catch {
            let msg = describe(error)
            session.appendLocal("执行失败：\(msg)", level: .error)
            session.finishFailure(msg)
        }
    }

    /// 构造流式跟踪 `/tmp/openclash.log` 增量行的动作脚本：
    /// 1. 仅读取操作前 `base` 行之后的新增行（不混入历史日志），并过滤 `[Watchdog]` 杂讯，
    ///    确保 Ruby 覆写脚本（Fake-IP-Filter）与异步防火墙脚本日志 100% 不遗漏；
    /// 2. 启动/重启类操作在 `/etc/init.d/openclash` 退出后，继续等待异步收尾日志直至看到
    ///    `OpenClash Start Successful` / 失败终态，或连续静默 2.5s（最长兜底 18s）。
    private func streamedOpenClashActionCommand(
        body: String,
        maxSeconds: Int = 60,
        waitForStartFinish: Bool = false
    ) -> String {
        let waitFlag = waitForStartFinish ? "1" : "0"
        return """
        LOGF=/tmp/openclash.log
        base=$(wc -l < "$LOGF" 2>/dev/null); [ -n "$base" ] || base=0
        cur=$base
        seen_finish=0
        RCF="/tmp/oc_act_$$.rc"
        OUTF="/tmp/oc_act_$$.out"
        rm -f "$RCF" "$OUTF"
        ( \(body) >"$OUTF" 2>&1; echo $? > "$RCF" ) &
        pid=$!
        HAS_USLEEP=0; command -v usleep >/dev/null 2>&1 && HAS_USLEEP=1
        ticks=0
        max_ticks=\(maxSeconds * 4)
        emit_new() {
          emitted=0
          [ -f "$LOGF" ] || return
          now=$(wc -l < "$LOGF" 2>/dev/null); [ -n "$now" ] || now=0
          if [ "$now" -lt "$cur" ]; then cur=0; fi
          if [ "$now" -gt "$cur" ]; then
            sed -n "$((cur+1)),$((now))p" "$LOGF" 2>/dev/null | while IFS= read -r ln; do
              case "$ln" in
                [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]?[0-9][0-9]:[0-9][0-9]:[0-9][0-9]*)
                  case "$ln" in *"[Watchdog]"*) continue ;; esac
                  printf '@@LOG@@%s\\n' "$ln"
                  ;;
                *) continue ;;
              esac
            done
            if sed -n "$((cur+1)),$((now))p" "$LOGF" 2>/dev/null | grep -Eq 'OpenClash Start Successful|Start Failed|启动成功|启动失败'; then
              seen_finish=1
            fi
            cur=$now
            emitted=1
          fi
        }
        while kill -0 "$pid" 2>/dev/null; do
          emit_new
          if [ "$HAS_USLEEP" -eq 1 ]; then usleep 250000; ticks=$((ticks+1)); else sleep 1; ticks=$((ticks+4)); fi
          [ "$ticks" -ge "$max_ticks" ] && break
        done
        wait "$pid" 2>/dev/null
        emit_new
        if [ "\(waitFlag)" = "1" ] && [ "$seen_finish" -eq 0 ]; then
          tail_ticks=0
          idle_ticks=0
          while [ "$tail_ticks" -lt 72 ]; do
            if [ "$HAS_USLEEP" -eq 1 ]; then usleep 250000; step=1; else sleep 1; step=4; fi
            tail_ticks=$((tail_ticks+step))
            emit_new
            [ "$seen_finish" -eq 1 ] && break
            if [ "$emitted" -eq 1 ]; then
              idle_ticks=0
            else
              idle_ticks=$((idle_ticks+step))
              [ "$idle_ticks" -ge 28 ] && break
            fi
          done
        fi
        if [ "$cur" -eq "$base" ] && [ -s "$OUTF" ]; then
          tail -n 12 "$OUTF" 2>/dev/null | while IFS= read -r ln; do
            printf '@@LOG@@%s\\n' "$ln"
          done
        fi
        rc=$(cat "$RCF" 2>/dev/null); [ -n "$rc" ] || rc=0
        rm -f "$RCF" "$OUTF"
        printf '@@DONE@@%s\\n' "$rc"
        true
        """
    }

    /// 构造流式订阅更新脚本：增量跟踪 `/tmp/openclash.log`（过滤 `[Watchdog]`），
    /// 末尾照旧输出 `@@RC` / `@@FILE` / `@@OCLOG` / `@@SUBLOG` 供 `parseSubscriptionDownload` 复用。
    private func streamedSubscriptionDownloadCommand(_ name: String) -> String {
        let cfg = shQuote("/etc/openclash/config/\(name).yaml")
        return lowPriority("""
        LOGF=/tmp/openclash.log
        base=$(wc -l < "$LOGF" 2>/dev/null); [ -n "$base" ] || base=0
        cur=$base
        B=/bin/bash
        [ -x "$B" ] || B=$(command -v bash 2>/dev/null)
        [ -n "$B" ] || B=/bin/sh
        if [ ! -f /usr/share/openclash/openclash.sh ]; then
          printf '@@LOG@@路由器上没有 /usr/share/openclash/openclash.sh（插件没装全？）\\n'
          echo @@RC
          echo 127
          echo @@FILE
          echo @@OCLOG
          echo "路由器上没有 /usr/share/openclash/openclash.sh（插件没装全？）"
          echo @@SUBLOG
        else
          RCF="/tmp/oc_sub_$$.rc"
          rm -f "$RCF" /tmp/oc_sub.log
          ( "$B" /usr/share/openclash/openclash.sh \(shQuote(name)) norestart >/tmp/oc_sub.log 2>&1; echo $? > "$RCF" ) &
          pid=$!
          HAS_USLEEP=0; command -v usleep >/dev/null 2>&1 && HAS_USLEEP=1
          ticks=0
          emit_new() {
            [ -f "$LOGF" ] || return
            now=$(wc -l < "$LOGF" 2>/dev/null); [ -n "$now" ] || now=0
            if [ "$now" -lt "$cur" ]; then cur=0; fi
            if [ "$now" -gt "$cur" ]; then
              sed -n "$((cur+1)),$((now))p" "$LOGF" 2>/dev/null | while IFS= read -r ln; do
                case "$ln" in
                  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]?[0-9][0-9]:[0-9][0-9]:[0-9][0-9]*)
                    case "$ln" in *"[Watchdog]"*) continue ;; esac
                    printf '@@LOG@@%s\\n' "$ln"
                    ;;
                  *) continue ;;
                esac
              done
              cur=$now
            fi
          }
          while kill -0 "$pid" 2>/dev/null; do
            emit_new
            if [ "$HAS_USLEEP" -eq 1 ]; then usleep 250000; ticks=$((ticks+1)); else sleep 1; ticks=$((ticks+4)); fi
            [ "$ticks" -ge 240 ] && break
          done
          wait "$pid" 2>/dev/null
          emit_new
          sub_rc=$(cat "$RCF" 2>/dev/null); [ -n "$sub_rc" ] || sub_rc=0
          rm -f "$RCF"
          echo @@RC
          echo "$sub_rc"
          echo @@FILE
          if [ -f \(cfg) ]; then
            t=$(stat -c %Y \(cfg) 2>/dev/null)
            [ -n "$t" ] || t=$(date -r \(cfg) +%s 2>/dev/null)
            echo "$t"
          fi
          echo @@OCLOG
          tail -n +$((base+1)) "$LOGF" 2>/dev/null | tail -n 12
          echo @@SUBLOG
          tail -n 8 /tmp/oc_sub.log 2>/dev/null
        fi
        true
        """)
    }

    private func action(_ command: String, title: String, subtitle: String) async {
        busy = true
        activityTitle = title
        activitySubtitle = subtitle
        defer {
            busy = false
            activityTitle = nil
            activitySubtitle = nil
        }
        do {
            _ = try await execute(command)
            try? await Task.sleep(for: .seconds(2))
            await refreshOpenClash()
            status = "已连接"
        } catch {
            presentError(describe(error))
        }
    }

    /// 访问检测。
    /// - Parameter silent: 「刚拿到状态顺手跑一次」用的静默模式：不弹全屏遮罩、
    ///   失败不弹红字，只在格子里显示结果，也不打扰正在进行的轮询。
    func checkAccess(silent: Bool = false) async {
        guard connected, !accessChecking else { return }
        if silent {
            // 快速来回切标签页时不重复跑；正在跑别的操作也让路。
            if let last = lastAccessCheckAt, Date().timeIntervalSince(last) < 15 { return }
            if busy { return }
            // 先让这一轮的数据落到界面上，再去跑检测。
            try? await Task.sleep(for: .milliseconds(1200))
            guard connected, !accessChecking, !Task.isCancelled else { return }
        }
        accessChecking = true
        defer { accessChecking = false }

        do {
            let sections = parseSections(try await execute(accessCommand))
            let text = sections["CHECK"] ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                if !silent { presentError("访问检测没有返回结果，请确认路由器可以执行 curl") }
                return
            }
            var results: [AccessCheck.Site: (Bool, Int)] = [:]
            for line in text.split(separator: "\n") {
                let fields = splitFields(line)
                guard fields.count >= 3, fields[0] == "C",
                      let site = AccessCheck.Site(rawValue: fields[1]) else { continue }
                let code = fields[2]
                let seconds = Double(fields.count > 3 ? fields[3] : "") ?? 0
                let ok = code != "000" && !code.isEmpty && seconds > 0
                results[site] = (ok, ok ? Int((seconds * 1000).rounded()) : 0)
            }
            guard !results.isEmpty else {
                if !silent { presentError("访问检测没有返回结果，请确认路由器可以执行 curl") }
                return
            }
            accessChecks = AccessCheck.Site.allCases.map { site in
                guard let result = results[site] else {
                    return AccessCheck(site: site)
                }
                var check = AccessCheck(site: site, tested: true)
                check.success = result.0
                check.latency = result.1
                return check
            }
            lastAccessCheckAt = Date()
            if !silent { clearError() }
        } catch {
            if !silent { presentError(describe(error)) }
        }
    }

    // MARK: - 风扇控制

    @ObservationIgnored private var fanRefreshing = false

    /// 读一次风扇状态：插件配置（gl-fanctrl）+ 官方温控配置（glfan）+ 温度 / 转速 / PWM + 服务运行态。
    ///
    /// 一条命令取全，失败也不弹红字：面板上有刷新按钮，重连之后自己会补上。
    func refreshFan() async {
        guard connected, !fanRefreshing else { return }
        fanRefreshing = true
        defer { fanRefreshing = false }
        do {
            let sections = parseSections(try await execute(fanStatusCommand, timeout: 12))
            var next = parseFan(sections)
            // 状态段完全没回来（通道被切断）时不要覆盖上一次的结果，
            // 否则面板会瞬间变成「未安装插件」。
            guard next.installed || next.officialSupported
                    || !(sections["FANCTRL"] ?? "").isEmpty
                    || !(sections["GLFAN"] ?? "").isEmpty else { return }
            next.loaded = true
            if next != fan { fan = next }
        } catch {
            return
        }
    }

    /// 只读运行态的一次刷新：温度 / 转速 / PWM / 守护进程，**不读 UCI 配置**。
    func refreshFanRuntime() async {
        guard connected, !fanBusy else { return }
        do {
            let sections = parseSections(try await execute(fanRuntimeCommand))
            // 三个段一个都没回来（通道忙、脚本被截断）就别动，
            // 否则界面会瞬间从「65°」跳成「—」。
            guard sections["FANTEMP"] != nil || sections["FANRPM"] != nil
                    || sections["FANPWM"] != nil else { return }
            var next = fan
            if let value = firstNumber(sections["FANTEMP"]) {
                next.temperature = value > 200 ? value / 1000 : value
            }
            if let value = firstNumber(sections["FANRPM"]) {
                next.rpm = value
            }
            if let pwm = parseFanPWM(sections["FANPWM"] ?? "") {
                next.pwmPercent = pwm
            }
            for line in (sections["FANSVC"] ?? "").split(separator: "\n") {
                if line.hasPrefix("plugin=") { next.pluginRunning = line.hasSuffix("1") }
                if line.hasPrefix("official=") { next.officialRunning = line.hasSuffix("1") }
            }
            if next != fan { fan = next }
        } catch {
            return
        }
    }

    /// 设置官方温控目标温度阈值（°C），写入 `/etc/config/glfan` 并重启 `/etc/init.d/gl_fan`。
    func applyOfficialFanTemperature(_ temperature: Int) async {
        guard connected, !fanBusy else { return }
        let low = min(max(fan.officialMinTemperature, 40), 85)
        let clamped = min(max(temperature, low), 90)
        fanBusy = true
        defer { fanBusy = false }
        let cmd = "uci -q set glfan.globals.temperature=\(clamped); uci -q commit glfan 2>/dev/null && echo committed; /etc/init.d/gl_fan restart >/dev/null 2>&1 || true; sleep 1; true"
        do {
            let output = try await execute(cmd)
            guard output.contains("committed") else {
                presentError("官方温控阈值写入失败：请确认路由器支持 glfan 配置")
                return
            }
            try? await Task.sleep(for: .milliseconds(900))
            await refreshFan()
            notice = Notice(kind: .ok, title: "官方温控阈值已应用", detail: "\(clamped) °C")
        } catch {
            presentError(describe(error))
        }
    }

    /// 接管开关：0 = 交回官方 gl_fan，1 = 由 gl-fanctrl 守护进程控制。
    func setFanEnabled(_ on: Bool) async {
        await fanAction([("enabled", on ? "1" : "0")])
    }

    /// 只切模式、不动参数。
    ///
    /// v1.28.28 起界面不再直接调它：`applyFanAuto` 自带 `mode=auto`、`setFanManual`
    /// 自带 `mode=manual`，一次提交就能把模式和参数一起写掉，先切模式再写参数是
    /// 两次 commit、两次重启守护进程。留着是给「只想改模式」的场合用。
    func setFanMode(_ mode: FanControlState.Mode) async {
        await fanAction([("mode", mode.rawValue)])
    }

    /// 应用整条自动温控曲线。
    ///
    /// 值在这里再夹一次：插件的 `/usr/share/gl-validator.d` 会按
    /// `wall_temp ≥ start_temp + 5`、`critical_temp ≥ wall_temp + 3` 校验，
    /// 不合法时 uci commit 被拒、风扇会在原地不动，用户只会看到「点了没反应」。
    func applyFanAuto(startTemp: Int, wallTemp: Int, criticalTemp: Int,
                      hysteresis: Int, startPercent: Int, maxPercent: Int,
                      pollInterval: Int) async {
        let start = min(max(startTemp, 35), 85)
        let wall = min(max(wallTemp, start + 5), 95)
        let critical = min(max(criticalTemp, wall + 3), 105)
        let hyst = min(max(hysteresis, 1), 10)
        let floor = min(max(startPercent, 0), 100)
        let ceiling = min(max(maxPercent, floor), 100)
        let poll = min(max(pollInterval, 1), 30)
        await fanAction([
            ("mode", "auto"),
            ("start_temp", "\(start)"),
            ("wall_temp", "\(wall)"),
            ("critical_temp", "\(critical)"),
            ("hysteresis", "\(hyst)"),
            ("start_percent", "\(floor)"),
            ("max_percent", "\(ceiling)"),
            ("poll_interval", "\(poll)")
        ])
    }

    /// 手动调速。`0` 表示停转；`1..100` 会被插件夹在「起转 PWM .. 最大 PWM」之间，
    /// 所以这里不自己兜底，交给守护进程按它自己的上下限处理。
    func setFanManual(_ percent: Int) async {
        await fanAction([
            ("mode", "manual"),
            ("manual_percent", "\(min(max(percent, 0), 100))")
        ])
    }

    /// 恢复插件默认配置（含 `enabled=0`，也就是把风扇交回官方服务）。
    func restoreFanDefaults() async {
        await fanAction([
            ("enabled", "0"),
            ("mode", "auto"),
            ("start_temp", "70"),
            ("wall_temp", "76"),
            ("critical_temp", "88"),
            ("hysteresis", "3"),
            ("start_percent", "35"),
            ("max_percent", "100"),
            ("manual_percent", "0"),
            ("poll_interval", "2")
        ])
    }

    /// 写配置 → commit → 重启插件服务 → 回读一遍。
    ///
    /// 重启是必须的：手动模式的 PWM、新的起转温度都要靠守护进程重新读配置才生效，
    /// 光 commit 的话要等它下一轮轮询（最长 30 秒），用户会以为没生效。
    private func fanAction(_ assignments: [(String, String)]) async {
        guard connected else { return }
        if fanBusy { return }
        fanBusy = true
        defer { fanBusy = false }
        do {
            let output = try await execute(fanWriteCommand(assignments))
            guard output.contains("committed") else {
                presentError("风扇配置没有写进去：检查 gl-fanctrl 是否装好，或温度参数是否被插件校验拒绝")
                return
            }
            // 给守护进程一点时间重新起风、把转速读出来，再回读状态。
            try? await Task.sleep(for: .milliseconds(900))
            await refreshFan()
        } catch {
            presentError(describe(error))
        }
    }

    /// 解析风扇状态命令的输出。
    private func parseFan(_ sections: [String: String]) -> FanControlState {
        var state = FanControlState()
        let dump = sections["FANCTRL"] ?? ""
        state.installed = dump.split(separator: "\n")
            .contains { String($0).trimmingCharacters(in: .whitespaces) == "installed" }

        // uci show 每行形如 `gl_fanctrl.<section>.<key>='<value>'`。
        // 段名可能是 `settings` 也可能是匿名的 `@fanctrl[0]`，所以只认最后一段的键名。
        for line in dump.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<eq].split(separator: ".").last.map(String.init) ?? ""
            let raw = String(line[line.index(after: eq)...])
            let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            switch key {
            case "enabled": state.enabled = value == "1" || value == "true"
            case "mode": state.mode = FanControlState.Mode(rawValue: value) ?? .auto
            case "start_temp": state.startTemp = Int(Double(value) ?? 70)
            case "wall_temp": state.wallTemp = Int(Double(value) ?? 76)
            case "critical_temp": state.criticalTemp = Int(Double(value) ?? 88)
            case "hysteresis": state.hysteresis = Int(Double(value) ?? 3)
            case "start_percent": state.startPercent = Int(Double(value) ?? 35)
            case "max_percent": state.maxPercent = Int(Double(value) ?? 100)
            case "manual_percent": state.manualPercent = Int(Double(value) ?? 0)
            case "poll_interval": state.pollInterval = Int(Double(value) ?? 2)
            default: break
            }
        }

        // 解析官方温控配置文件（/etc/config/glfan）。
        let glfanDump = sections["GLFAN"] ?? ""
        state.officialSupported = glfanDump.split(separator: "\n")
            .contains { String($0).trimmingCharacters(in: .whitespaces) == "supported" }
        for line in glfanDump.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<eq].split(separator: ".").last.map(String.init) ?? ""
            let raw = String(line[line.index(after: eq)...])
            let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            switch key {
            case "enabled": state.officialEnabled = value != "0" && value != "false"
            case "temperature":
                if let d = Double(value) {
                    let v = Int(d)
                    if v >= 30, v <= 105 { state.officialTemperature = v }
                }
            case "minimum_temperature":
                if let d = Double(value) {
                    let v = Int(d)
                    if v >= 30, v <= 85 { state.officialMinTemperature = v }
                }
            case "warn_temperature":
                if let d = Double(value) {
                    let v = Int(d)
                    if v >= 30, v <= 95 { state.officialWarnTemperature = v }
                }
            default: break
            }
        }

        // 温度：/proc/gl-hw-info/temperature 是摄氏度，thermal_zone 是毫摄氏度，
        // 两者混在同一个段里按行输出，靠「大于 200 就除以 1000」区分。
        if let value = firstNumber(sections["FANTEMP"]) {
            state.temperature = value > 200 ? value / 1000 : value
        }
        if let value = firstNumber(sections["FANRPM"]) {
            state.rpm = value
        }

        // PWM：cooling_device 里可能不止一个（CPU 降频也是 cooling_device），
        // 优先取 type 里带 fan / pwm 的那个，都没有才退回第一个。
        if let pwm = parseFanPWM(sections["FANPWM"] ?? "") {
            state.pwmPercent = pwm
        }

        for line in (sections["FANSVC"] ?? "").split(separator: "\n") {
            if line.hasPrefix("plugin=") { state.pluginRunning = line.hasSuffix("1") }
            if line.hasPrefix("official=") { state.officialRunning = line.hasSuffix("1") }
        }
        return state
    }

    /// `type cur_state max_state` 一行一台 cooling_device，换算成百分比。
    /// 全量读和只读运行态两条路径共用，免得两处口径慢慢走偏。
    private func parseFanPWM(_ text: String) -> Int? {
        var pwm: (current: Int, max: Int)?
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count >= 3,
                  let current = Int(fields[1]),
                  let maxState = Int(fields[2]), maxState > 0 else { continue }
            let type = String(fields[0]).lowercased()
            if type.contains("fan") || type.contains("pwm") {
                pwm = (current, maxState)
                break
            }
            if pwm == nil { pwm = (current, maxState) }
        }
        guard let pwm else { return nil }
        return Int((Double(pwm.current) / Double(pwm.max) * 100).rounded())
    }

    /// 取第一行里的第一个数字（`1234`、`53.4`、`1234 RPM` 都认）。
    private func firstNumber(_ text: String?) -> Double? {
        guard let text else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = String(line).trimmingCharacters(in: .whitespaces)
            let head = trimmed.prefix { $0.isNumber || $0 == "." || $0 == "-" }
            if let value = Double(head) { return value }
        }
        return nil
    }

    // MARK: - 定时任务（gl_timer，v3.6.6 从零重写）

    /// 读取全部定时任务配置、硬件能力（LED / 屏幕 / 无线频段 / MLO / 访客）与路由器实时时钟（v3.6.9 增强断线自愈）。
    func refreshSchedule() async {
        // 若正在静默重连中，先短暂等待连接恢复再读取。
        if reconnecting {
            for _ in 0..<25 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                if !reconnecting { break }
            }
        }
        if !connected {
            let recovered = await reconnect(force: true, quiet: true)
            if !recovered {
                schedule.loadError = "当前未连接到路由器，请检查连接后重试。"
                return
            }
        }

        func fetchOnce() async throws -> ScheduleState? {
            let output = try await execute(scheduleStatusCommand, timeout: 20)
            let sections = parseSections(output)
            let nowText = (sections["NOW"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hwText = (sections["HW"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let timerText = (sections["TIMER"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let wirelessText = (sections["WIRELESS"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nowText.isEmpty || !hwText.isEmpty || !timerText.isEmpty || !wirelessText.isEmpty else {
                return nil
            }
            var next = parseSchedule(sections)
            next.loaded = true
            next.loadError = nil
            return next
        }

        do {
            if let next = try await fetchOnce() {
                schedule = next
                return
            }
        } catch is CancellationError {
            return
        } catch {
            // 首次失败可能是设置页空闲期间 SSH 已被路由器或系统断开，自动静默重连一次并重拉。
            if Task.isCancelled { return }
            let recovered = await reconnect(force: true, quiet: true)
            if recovered {
                do {
                    if let next = try await fetchOnce() {
                        schedule = next
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    schedule.loadError = describe(error)
                    return
                }
            }
            schedule.loadError = describe(error)
            return
        }

        let recovered = await reconnect(force: true, quiet: true)
        if recovered {
            do {
                if let next = try await fetchOnce() {
                    schedule = next
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                schedule.loadError = describe(error)
                return
            }
        }
        schedule.loadError = schedule.loaded
            ? "未收到路由器定时配置响应，请重试。"
            : "未收到路由器定时配置响应，请检查连接后重试。"
    }

    /// 一键打开 `gl_timer.global.enable` 总闸门并重新生成全部 crontab。
    func enableScheduleMaster() async -> String? {
        await commitSchedule(
            sections: [:],
            globalSets: [("enable", "1")],
            expectMasterOn: true,
            verifyCronFile: nil,
            verifyTokens: [],
            noticeTitle: "定时总开关已开启",
            noticeDetail: "路由器 crond 已重新加载"
        )
    }

    /// 保存定时重启配置。
    func saveRebootSchedule(_ config: TimerRebootConfig) async -> String? {
        let days = TimerWeek.uciValue(config.week)
        let hour = String(format: "%02d", ((config.minutes / 60) % 24 + 24) % 24)
        let min = String(format: "%02d", ((config.minutes % 60) + 60) % 60)
        return await commitSchedule(
            sections: [
                "reboot": [
                    ("enable", config.enabled ? "1" : "0"),
                    ("hour", hour),
                    ("min", min),
                    ("week", days)
                ]
            ],
            globalSets: [],
            expectMasterOn: config.enabled,
            verifyCronFile: "reboot",
            verifyTokens: config.enabled ? ["reboot"] : [],
            noticeTitle: config.enabled ? "定时重启已启用" : "定时重启已关闭",
            noticeDetail: config.enabled ? config.summary : ""
        )
    }

    /// 保存指示灯定时配置（`/etc/init.d/gl_led`）。
    func saveLedSchedule(_ range: TimerRange) async -> String? {
        if range.enabled && range.isSameTime {
            return "开启时间与关闭时间不能相同。"
        }
        return await commitSchedule(
            sections: ["led": timerRangeAssignments(range)],
            globalSets: [],
            expectMasterOn: range.enabled,
            verifyCronFile: "led",
            verifyTokens: range.enabled ? ["/etc/init.d/gl_led turnon", "/etc/init.d/gl_led turnoff"] : [],
            noticeTitle: range.enabled ? "指示灯定时已更新" : "指示灯定时已关闭",
            noticeDetail: range.enabled ? range.summary() : ""
        )
    }

    /// 保存机身屏幕定时配置（`gl_timer_control_screen`）。
    func saveScreenSchedule(_ range: TimerRange) async -> String? {
        if range.enabled && range.isSameTime {
            return "开启时间与关闭时间不能相同。"
        }
        return await commitSchedule(
            sections: ["screen": timerRangeAssignments(range)],
            globalSets: [],
            expectMasterOn: range.enabled,
            verifyCronFile: "screen",
            verifyTokens: range.enabled ? ["gl_timer_control_screen turnon", "gl_timer_control_screen turnoff"] : [],
            noticeTitle: range.enabled ? "屏幕定时已更新" : "屏幕定时已关闭",
            noticeDetail: range.enabled ? range.summary() : ""
        )
    }

    /// 保存单个 Wi-Fi 频段定时配置，并同步写入 `gl_timer.global.<BAND>_func`。
    func saveWifiBandSchedule(_ item: TimerWifiBand) async -> String? {
        let mode = item.effectiveMode
        var sections: [String: [(String, String)]] = [:]
        var verifyTokens: [String] = []

        switch mode {
        case .powerSwitch:
            if item.power.enabled && item.power.isSameTime {
                return "切换时间与恢复时间不能相同。"
            }
            let swH = String(format: "%02d", ((item.power.switchMinutes / 60) % 24 + 24) % 24)
            let swM = String(format: "%02d", ((item.power.switchMinutes % 60) + 60) % 60)
            let rsH = String(format: "%02d", ((item.power.restoreMinutes / 60) % 24 + 24) % 24)
            let rsM = String(format: "%02d", ((item.power.restoreMinutes % 60) + 60) % 60)
            sections[item.powerSection] = [
                ("enable", item.power.enabled ? "1" : "0"),
                ("func", "power_switch"),
                ("band", item.band),
                ("guest", "0"),
                ("switch_hour", swH),
                ("switch_min", swM),
                ("switch_power", item.power.switchPower.rawValue),
                ("restore_hour", rsH),
                ("restore_min", rsM),
                ("restore_power", item.power.restorePower.rawValue),
                ("week", TimerWeek.uciValue(item.power.week))
            ]
            if item.power.enabled {
                verifyTokens.append("gl_timer_control_wifi power_switch \(item.power.switchPower.rawValue) \(item.band)")
                verifyTokens.append("gl_timer_control_wifi power_switch \(item.power.restorePower.rawValue) \(item.band)")
            }
        case .turnOnOff:
            if item.main.enabled && item.main.isSameTime {
                return "主 Wi-Fi 的开启时间与关闭时间不能相同。"
            }
            if item.guestAvailable && item.guest.enabled && item.guest.isSameTime {
                return "访客 Wi-Fi 的开启时间与关闭时间不能相同。"
            }
            sections[item.mainSection] = timerRangeAssignments(item.main) + [
                ("func", "turn_onoff"),
                ("band", item.band),
                ("guest", "0")
            ]
            if item.main.enabled {
                verifyTokens.append("gl_timer_control_wifi turn_onoff turnon \(item.band) 0")
            }
            if item.guestAvailable {
                sections[item.guestSection] = timerRangeAssignments(item.guest) + [
                    ("func", "turn_onoff"),
                    ("band", item.band),
                    ("guest", "1")
                ]
                if item.guest.enabled && schedule.routerMode == "router" && !schedule.lanGuestConflict {
                    verifyTokens.append("gl_timer_control_wifi turn_onoff turnon \(item.band) 1")
                }
            }
        }

        return await commitSchedule(
            sections: sections,
            globalSets: [("\(item.band)_func", mode.rawValue)],
            expectMasterOn: item.isAnyEnabled,
            verifyCronFile: "wifi",
            verifyTokens: verifyTokens,
            noticeTitle: "\(item.title) 定时已保存",
            noticeDetail: item.activeSummary
        )
    }

    private func timerRangeAssignments(_ range: TimerRange) -> [(String, String)] {
        let onH = String(format: "%02d", ((range.startMinutes / 60) % 24 + 24) % 24)
        let onM = String(format: "%02d", ((range.startMinutes % 60) + 60) % 60)
        let offH = String(format: "%02d", ((range.endMinutes / 60) % 24 + 24) % 24)
        let offM = String(format: "%02d", ((range.endMinutes % 60) + 60) % 60)
        return [
            ("enable", range.enabled ? "1" : "0"),
            ("turnon_hour", onH),
            ("turnon_min", onM),
            ("turnoff_hour", offH),
            ("turnoff_min", offM),
            ("week", TimerWeek.uciValue(range.week))
        ]
    }

    private func commitSchedule(sections: [String: [(String, String)]],
                                globalSets: [(String, String)],
                                expectMasterOn: Bool,
                                verifyCronFile: String?,
                                verifyTokens: [String],
                                noticeTitle: String,
                                noticeDetail: String) async -> String? {
        guard connected else { return "路由器未连接，请重新连接后再试。" }
        guard !scheduleBusy else { return "正在保存上一项设置，请稍候再试。" }
        scheduleBusy = true
        defer { scheduleBusy = false }

        do {
            let cmd = buildScheduleCommitCommand(sections: sections,
                                                 globalSets: globalSets,
                                                 expectMasterOn: expectMasterOn,
                                                 verifyCronFile: verifyCronFile)
            let output = try await execute(cmd)
            guard output.contains("@@COMMITTED") else {
                return "写入 /etc/config/gl_timer 失败，路由器拒绝了配置提交。"
            }

            if !verifyTokens.isEmpty {
                let cronOutput = parseSections(output)["CRON"] ?? ""
                for token in verifyTokens where !cronOutput.contains(token) {
                    return "配置已保存，但固件未能生成对应的定时任务条目，请检查路由器配置或定时总开关。"
                }
            }

            await refreshSchedule()
            notice = Notice(kind: .ok, title: noticeTitle, detail: noticeDetail)
            return nil
        } catch {
            return describe(error)
        }
    }

    // MARK: - 指示灯即时开关与一键重启（v3.8.12）

    /// 按需探测路由器是否支持 GL.iNet `gl_led` 指示灯控制并同步当前开关状态。
    ///
    /// v3.8.14 起有四条触发路径（都是事件驱动，不进 2 秒轮询）：
    /// 进设置页、切到设置页、App 回前台、关掉内置网页后台。
    /// 用户反馈「从网页后台关掉指示灯，App 里状态不变」——说的正是第三条和第四条没接上。
    func refreshLedState() async {
        guard connected, !ledBusy else { return }
        let cmd = """
        if [ -x /etc/init.d/gl_led ]; then
            echo "SUPPORTED=1"
            val=$(uci -q get gl_led.global.led_enable 2>/dev/null || true)
            echo "VAL=${val:-1}"
        else
            echo "SUPPORTED=0"
        fi
        """
        do {
            let output = try await execute(cmd, timeout: 10)
            var supported = false
            var valStr = "1"
            for rawLine in output.split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line == "SUPPORTED=1" {
                    supported = true
                } else if line == "SUPPORTED=0" {
                    supported = false
                } else if line.hasPrefix("VAL=") {
                    valStr = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            ledSupported = supported
            if supported {
                ledEnabled = (valStr != "0")
            }
            ledLoaded = true
        } catch {
            // 探测失败不强制清空已缓存状态，避免设置页无故闪烁。
            // 但要把「已加载」标上（v3.8.14）：否则一次超时会让骨架行永远转下去，
            // 用户连开关都碰不到。
            ledLoaded = true
        }
    }

    /// 立即切换路由器指示灯开关（严格对齐 GL.iNet `gl_led` RPC 逻辑并回读校验）。
    func setLedEnabled(_ enable: Bool) async {
        guard connected else {
            presentError("路由器未连接，请重新连接后再试。")
            return
        }
        guard !ledBusy else { return }
        let previous = ledEnabled
        let targetVal = enable ? "1" : "0"
        ledEnabled = enable
        ledBusy = true
        defer { ledBusy = false }

        let cmd = """
        if [ ! -x /etc/init.d/gl_led ]; then
            echo "UNSUPPORTED"
            exit 0
        fi
        uci -q get gl_led.global >/dev/null 2>&1 || uci set gl_led.global=global
        uci set gl_led.global.led_enable='\(targetVal)'
        uci commit gl_led
        sync
        /etc/init.d/gl_led restart >/dev/null 2>&1 || true
        /etc/init.d/gl_led restart_iot_led >/dev/null 2>&1 || true
        actual=$(uci -q get gl_led.global.led_enable 2>/dev/null || true)
        echo "LED_VAL=${actual:-1}"
        """
        do {
            let output = try await execute(cmd, timeout: 15)
            if output.contains("UNSUPPORTED") {
                ledSupported = false
                ledLoaded = true
                ledEnabled = previous
                presentError("当前固件未安装 gl_led 服务，无法通过脚本切换指示灯。")
                return
            }
            let matched = output
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .last { $0.hasPrefix("LED_VAL=") }
            let actual = matched.map { String($0.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            guard actual == targetVal else {
                ledEnabled = previous
                presentError("指示灯设置未能持久化到固件配置，请稍后重试。")
                return
            }
            ledSupported = true
            ledLoaded = true
            ledEnabled = enable
            notice = Notice(
                kind: .ok,
                title: enable ? "指示灯已开启" : "指示灯已关闭",
                detail: enable ? "路由器状态指示灯已恢复点亮。" : "路由器状态指示灯已熄灭，配置已保存。"
            )
        } catch {
            ledEnabled = previous
            presentError(describe(error))
        }
    }

    /// 脱离子进程优雅重启路由器（保留自动重连能力，不直接断开导致无法恢复）。
    func rebootRouter() async {
        guard connected else {
            presentError("路由器未连接，请重新连接后再试。")
            return
        }
        guard !rebootingRouter else { return }
        rebootingRouter = true
        defer { rebootingRouter = false }
        autoReconnectPaused = false

        do {
            let output = try await execute(
                "sync; (sleep 1; reboot) >/dev/null 2>&1 </dev/null & echo OK",
                timeout: 10
            )
            if output.contains("OK") {
                notice = Notice(
                    kind: .info,
                    title: "路由器正在重启",
                    detail: "已发送重启指令，Wi-Fi 与当前监控连接将暂时中断约 1–2 分钟。"
                )
            } else {
                presentError("未能确认重启指令执行结果，请检查路由器状态。")
            }
        } catch {
            presentError("重启指令发送失败：\(describe(error))")
        }
    }

    // MARK: - DPI 数据统计（v3.9.0）

    private func glSessionCallCommand(module: String, funcName: String, params: [String: Any]) -> String {
        let payload: [String: Any] = [
            "module": module,
            "func": funcName,
            "params": params
        ]
        let jsonString: String
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
           let str = String(data: data, encoding: .utf8) {
            jsonString = str
        } else {
            jsonString = "{\"module\":\"\(module)\",\"func\":\"\(funcName)\",\"params\":{}}"
        }
        return "ubus call gl-session call \(shQuote(jsonString)) 2>/dev/null || true"
    }

    private func parseGlSessionResult(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start <= end else { return nil }
        let slice = String(trimmed[start...end])
        guard let data = slice.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let result = root["result"] as? [String: Any] {
            return result
        }
        return nil
    }

    private func dpiDouble(_ any: Any?) -> Double {
        if let v = any as? Double { return v }
        if let v = any as? Int64 { return Double(v) }
        if let v = any as? Int { return Double(v) }
        if let v = any as? NSNumber { return v.doubleValue }
        if let s = any as? String, let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return v
        }
        return 0
    }

    private func dpiInt(_ any: Any?) -> Int {
        if let v = any as? Int { return v }
        if let v = any as? NSNumber { return v.intValue }
        if let s = any as? String, let v = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return v
        }
        return 0
    }

    private func dpiInt64(_ any: Any?) -> Int64 {
        if let v = any as? Int64 { return v }
        if let v = any as? Int { return Int64(v) }
        if let v = any as? NSNumber { return v.int64Value }
        if let s = any as? String, let v = Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return v
        }
        return 0
    }

    private func dpiBool(_ any: Any?) -> Bool {
        if let b = any as? Bool { return b }
        if let n = any as? NSNumber { return n.intValue != 0 }
        if let s = any as? String {
            let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "1" || lower == "true"
        }
        return false
    }

    private func dpiString(_ any: Any?) -> String {
        if let s = any as? String { return s }
        if let n = any as? NSNumber { return n.stringValue }
        return ""
    }

    private func parseDpiBuckets(_ raw: Any?) -> [DpiTimeBucket] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.map { item in
            let dl = dpiDouble(item["download"])
            let ul = dpiDouble(item["upload"])
            let tot = dpiDouble(item["total"])
            return DpiTimeBucket(
                startTime: dpiInt(item["start_time"]),
                endTime: dpiInt(item["end_time"]),
                download: dl,
                upload: ul,
                total: tot > 0 ? tot : (dl + ul)
            )
        }
        .sorted { $0.startTime < $1.startTime }
    }

    private func parseDpiClients(_ raw: Any?) -> [DpiClientTraffic] {
        // 固件空记录时 Lua cjson 会将空表编码成 JSON 数组 `[]`；有数据时才是对象字典。
        guard let dict = raw as? [String: Any] else { return [] }
        var out: [DpiClientTraffic] = []
        for (mac, value) in dict {
            guard let info = value as? [String: Any] else { continue }
            let dl = dpiDouble(info["download"])
            let ul = dpiDouble(info["upload"])
            let tot = dpiDouble(info["total"])
            out.append(DpiClientTraffic(
                mac: mac.uppercased(),
                hostname: dpiString(info["hostname"]),
                download: dl,
                upload: ul,
                total: tot > 0 ? tot : (dl + ul),
                packets: dpiInt64(info["packets"]),
                lastActiveTime: dpiInt(info["last_active_time"]),
                lastActiveRelative: dpiString(info["last_active_relative"])
            ))
        }
        return out.sorted { $0.total > $1.total }
    }

    /// 按需读取 DPI 引擎状态、版本、数据统计开关以及指定时间窗口的流量总览（不进 2 秒轮询）。
    func refreshDpiOverview(window: DpiTimeWindow? = nil) async {
        let targetWindow = window ?? dpiState.window
        if dpiState.window != targetWindow {
            dpiState.window = targetWindow
        }
        guard connected else { return }

        dpiRequestToken += 1
        let token = dpiRequestToken
        dpiLoading = true
        defer {
            if token == dpiRequestToken {
                dpiLoading = false
            }
        }

        let statusCmd = glSessionCallCommand(module: "dpi", funcName: "get_dpi_status", params: [:])
        let cfgCmd = glSessionCallCommand(module: "dpi", funcName: "get_dpi_config", params: [:])
        let ruleCmd = glSessionCallCommand(module: "flow_statistics", funcName: "get_statistics_rule", params: [:])
        let flowCmd = glSessionCallCommand(
            module: "flow_statistics",
            funcName: "get_flow_statistics",
            params: ["time": targetWindow.rawValue, "type": "app"]
        )
        let allCmd = glSessionCallCommand(
            module: "flow_statistics",
            funcName: "get_app_flow_statistics",
            params: ["time": targetWindow.rawValue, "application_id": "-1", "application_name": "all_traffic"]
        )

        let script = """
        echo @@DPI_STATUS
        \(statusCmd)
        echo @@DPI_CFG
        \(cfgCmd)
        echo @@DPI_RULE
        \(ruleCmd)
        echo @@DPI_FLOW
        \(flowCmd)
        echo @@DPI_ALL
        \(allCmd)
        """

        do {
            let output = try await execute(script, timeout: 15)
            guard token == dpiRequestToken else { return }
            let sections = parseSections(output)

            var next = dpiState
            next.window = targetWindow

            if let statusRes = parseGlSessionResult(sections["DPI_STATUS"] ?? "") {
                next.engine.ready = (dpiString(statusRes["status"]) == "1")
                let statusLib = dpiString(statusRes["lib_version"])
                if !statusLib.isEmpty {
                    next.engine.libVersion = statusLib
                }
            }
            if let cfgRes = parseGlSessionResult(sections["DPI_CFG"] ?? "") {
                let ota = dpiString(cfgRes["ota_version"])
                if !ota.isEmpty { next.engine.programVersion = ota }
                let cfgLib = dpiString(cfgRes["lib_version"])
                if !cfgLib.isEmpty { next.engine.libVersion = cfgLib }
            }

            if let ruleRes = parseGlSessionResult(sections["DPI_RULE"] ?? "") {
                next.enabled = dpiBool(ruleRes["enable"])
                dpiEnabled = next.engine.ready && next.enabled
            }

            if next.engine.ready && next.enabled {
                var parsedApps: [DpiAppTraffic] = []
                var foundAllDownload: Double = 0
                var foundAllUpload: Double = 0
                var foundAllTotal: Double = 0
                var hasAllTraffic = false

                if let flowRes = parseGlSessionResult(sections["DPI_FLOW"] ?? ""),
                   let appList = flowRes["applications"] as? [[String: Any]] {
                    for item in appList {
                        let appId = dpiString(item["application_id"])
                        let appName = dpiString(item["application_name"])
                        let label = dpiString(item["label"])
                        let icon = dpiString(item["icon"])
                        let dl = dpiDouble(item["download"])
                        let ul = dpiDouble(item["upload"])
                        let totRaw = dpiDouble(item["total"])
                        let tot = totRaw > 0 ? totRaw : (dl + ul)
                        let packets = dpiInt64(item["packets"])

                        if appId == "-1" || appName == "all_traffic" {
                            hasAllTraffic = true
                            foundAllDownload = dl
                            foundAllUpload = ul
                            foundAllTotal = tot
                        } else {
                            parsedApps.append(DpiAppTraffic(
                                applicationId: appId,
                                applicationName: appName,
                                label: label,
                                iconURL: icon,
                                download: dl,
                                upload: ul,
                                total: tot,
                                packets: packets
                            ))
                        }
                    }
                }

                parsedApps.sort { $0.total > $1.total }
                next.apps = parsedApps

                if hasAllTraffic {
                    next.totalDownload = foundAllDownload
                    next.totalUpload = foundAllUpload
                    next.totalBytes = foundAllTotal
                } else {
                    let sumDl = parsedApps.reduce(0) { $0 + $1.download }
                    let sumUl = parsedApps.reduce(0) { $0 + $1.upload }
                    next.totalDownload = sumDl
                    next.totalUpload = sumUl
                    next.totalBytes = sumDl + sumUl
                }

                if let allRes = parseGlSessionResult(sections["DPI_ALL"] ?? "") {
                    next.buckets = parseDpiBuckets(allRes["time_series"])
                    next.clients = parseDpiClients(allRes["mac_addresses"])
                } else {
                    next.buckets = []
                    next.clients = []
                }
            } else {
                next.totalDownload = 0
                next.totalUpload = 0
                next.totalBytes = 0
                next.apps = []
                next.buckets = []
                next.clients = []
            }

            next.loaded = true
            next.error = nil
            dpiState = next
        } catch {
            guard token == dpiRequestToken else { return }
            dpiState.loaded = true
            dpiState.error = describe(error)
        }
    }

    /// 读取单个应用在指定时间窗口下的详情（分时曲线、设备访问列表、应用介绍等）。
    func fetchDpiAppDetail(app: DpiAppTraffic, window: DpiTimeWindow) async -> (detail: DpiAppDetail?, error: String?) {
        guard connected else { return (nil, "路由器未连接，请重新连接后再试。") }
        let cmd = glSessionCallCommand(
            module: "flow_statistics",
            funcName: "get_app_flow_statistics",
            params: [
                "time": window.rawValue,
                "application_id": app.applicationId,
                "application_name": app.applicationName
            ]
        )
        do {
            let output = try await execute(cmd, timeout: 15)
            guard let res = parseGlSessionResult(output) else {
                return (nil, "未能解析应用详情数据。")
            }
            let errText = dpiString(res["error"])
            if !errText.isEmpty {
                return (nil, errText)
            }
            let totalDl = res["total_download"] != nil ? dpiDouble(res["total_download"]) : app.download
            let totalUl = res["total_upload"] != nil ? dpiDouble(res["total_upload"]) : app.upload
            let detail = DpiAppDetail(
                applicationId: app.applicationId,
                applicationName: app.applicationName,
                label: {
                    let s = dpiString(res["label"])
                    return s.isEmpty ? app.displayName : s
                }(),
                logoURL: dpiString(res["logo"]).isEmpty ? app.iconURL : dpiString(res["logo"]),
                url: dpiString(res["url"]),
                desc: dpiString(res["desc"]),
                blocked: dpiBool(res["application_block"]),
                totalDownload: totalDl,
                totalUpload: totalUl,
                buckets: parseDpiBuckets(res["time_series"]),
                clients: parseDpiClients(res["mac_addresses"])
            )
            return (detail, nil)
        } catch {
            return (nil, describe(error))
        }
    }

    private func dpiEngineErrorText(_ code: Int) -> String {
        switch code {
        case -1, -2, -7:
            return "开启 DPI 引擎请求失败，请检查路由器网络后重试。"
        case -3:
            return "开启 DPI 引擎未收到服务响应，请稍后重试。"
        case -4:
            return "DPI 引擎返回数据格式异常。"
        case -5:
            return "路由器 DPI 引擎许可校验未通过。"
        case -9:
            return "缺少 DPI 引擎配置信息。"
        case -10:
            return "开启 DPI 引擎网络超时，请检查路由器外网连接。"
        default:
            return "开启 DPI 引擎失败（错误码 \(code)）。"
        }
    }

    /// 切换 DPI 数据统计开关并回读确认（开启统计前若基础引擎未就绪，会自动先激活 DPI 基础服务）。
    func setDpiFlowEnabled(_ enable: Bool) async {
        guard connected else {
            let msg = "路由器未连接，请重新连接后再试。"
            dpiState.error = msg
            presentError(msg)
            return
        }
        guard !dpiBusy else { return }
        let previousEnabled = dpiState.enabled
        let previousReady = dpiState.engine.ready
        dpiState.error = nil
        dpiEnabled = dpiState.engine.ready && enable
        dpiState.enabled = enable
        dpiBusy = true
        defer { dpiBusy = false }

        do {
            if enable && !dpiState.engine.ready {
                let basePayload = "{\"module\":\"dpi\",\"func\":\"enable_dpi_base_service\",\"params\":{\"enable\":true}}"
                let baseCmd = "ubus call gl-session call \(shQuote(basePayload)) 2>/dev/null || true"
                let cpOffCmd = "ubus call gl-session call '{\"module\":\"dpi\",\"func\":\"set_content_protection\",\"params\":{\"enable\":false,\"category_list\":[\"gambling\",\"adult\",\"malware\"],\"app_list\":[],\"domain_list\":[]}}' 2>/dev/null || true"
                let statusCmd = glSessionCallCommand(module: "dpi", funcName: "get_dpi_status", params: [:])
                let baseScript = """
                CP_PREV=$(uci -q get gl_dpi_content_protection.content_protection.enabled 2>/dev/null || echo 0)
                CP_CATS=$(uci -q get gl_dpi_content_protection.content_protection.category 2>/dev/null || true)
                echo @@DPI_BASE
                \(baseCmd)
                if [ "$CP_PREV" != "1" ]; then
                    if [ -n "$CP_CATS" ]; then
                        uci set gl_dpi_content_protection.content_protection.enabled='0' 2>/dev/null || true
                        uci commit gl_dpi_content_protection 2>/dev/null || true
                        ubus call gl-session call '{"module":"dpi","func":"set_content_protection","params":{"enable":false,"category_list":['"$(printf '"%s",' $CP_CATS | sed 's/,$//')"'],"app_list":[],"domain_list":[]}}' 2>/dev/null || true
                    else
                        \(cpOffCmd)
                    fi
                fi
                sleep 1
                echo @@DPI_STATUS
                \(statusCmd)
                """
                let baseOut = try await execute(baseScript, timeout: 65)
                let baseSections = parseSections(baseOut)
                if let baseRes = parseGlSessionResult(baseSections["DPI_BASE"] ?? ""),
                   baseRes["status"] != nil {
                    let code = dpiInt(baseRes["status"])
                    if code != 0 && code != -8 {
                        let msg = dpiEngineErrorText(code)
                        dpiState.engine.ready = previousReady
                        dpiState.enabled = previousEnabled
                        dpiEnabled = previousReady && previousEnabled
                        dpiState.error = msg
                        presentError(msg)
                        return
                    }
                }
                var nowReady = false
                if let statusRes = parseGlSessionResult(baseSections["DPI_STATUS"] ?? "") {
                    nowReady = (dpiString(statusRes["status"]) == "1")
                    let lib = dpiString(statusRes["lib_version"])
                    if !lib.isEmpty { dpiState.engine.libVersion = lib }
                }
                guard nowReady else {
                    let msg = "DPI 基础引擎尚未就绪，请检查路由器联网状态后重试。"
                    dpiState.engine.ready = false
                    dpiState.enabled = previousEnabled
                    dpiEnabled = false
                    dpiState.error = msg
                    presentError(msg)
                    return
                }
                dpiState.engine.ready = true
            }

            // 严格手拼 JSON 布尔字面量 true / false，避免 Swift Bool 被 Foundation NSNumber 序列化成 0 / 1 导致固件 Lua 端误判为 truthy。
            let boolLiteral = enable ? "true" : "false"
            let timeValue = dpiState.window.rawValue
            let setPayload = "{\"module\":\"flow_statistics\",\"func\":\"set_statistics_rule\",\"params\":{\"enable\":\(boolLiteral),\"time\":\"\(timeValue)\",\"type\":\"app\"}}"
            let setCmd = "ubus call gl-session call \(shQuote(setPayload)) 2>/dev/null || true"
            let readCmd = glSessionCallCommand(
                module: "flow_statistics",
                funcName: "get_statistics_rule",
                params: [:]
            )
            let script = """
            \(setCmd)
            sleep 1
            echo @@RULE
            \(readCmd)
            """

            let output = try await execute(script, timeout: 20)
            let sections = parseSections(output)
            guard let ruleRes = parseGlSessionResult(sections["RULE"] ?? "") else {
                dpiState.enabled = previousEnabled
                dpiEnabled = dpiState.engine.ready && previousEnabled
                let msg = "未能读取数据统计规则状态，请稍后重试。"
                dpiState.error = msg
                presentError(msg)
                return
            }
            let actual = dpiBool(ruleRes["enable"])
            guard actual == enable else {
                dpiState.enabled = actual
                dpiEnabled = dpiState.engine.ready && actual
                let msg = "路由器未能应用数据统计开关状态，请检查是否与其它功能冲突。"
                dpiState.error = msg
                presentError(msg)
                return
            }
            dpiState.enabled = enable
            dpiEnabled = dpiState.engine.ready && enable
            dpiState.error = nil
            if enable {
                await refreshDpiOverview(window: dpiState.window)
            } else {
                dpiState.totalDownload = 0
                dpiState.totalUpload = 0
                dpiState.totalBytes = 0
                dpiState.apps = []
                dpiState.buckets = []
                dpiState.clients = []
                dpiState.loaded = true
            }
            notice = Notice(
                kind: .ok,
                title: (!previousReady && enable) ? "DPI 引擎与数据统计已开启" : (enable ? "数据统计已开启" : "数据统计已关闭"),
                detail: enable ? "DPI 引擎已开始在本地统计各应用与设备流量。" : "已停止流量统计采集。"
            )
        } catch {
            dpiState.engine.ready = previousReady
            dpiState.enabled = previousEnabled
            dpiEnabled = previousReady && previousEnabled
            let msg = describe(error)
            dpiState.error = msg
            presentError(msg)
        }
    }

    /// 清空路由器本地保存的 DPI 数据统计记录。
    func clearDpiStatistics() async {
        guard connected else {
            presentError("路由器未连接，请重新连接后再试。")
            return
        }
        guard !dpiBusy else { return }
        dpiBusy = true
        defer { dpiBusy = false }

        let clearCmd = glSessionCallCommand(
            module: "flow_statistics",
            funcName: "clear_statistics",
            params: [:]
        )
        do {
            _ = try await execute("\(clearCmd)\nsleep 1", timeout: 20)
            await refreshDpiOverview(window: dpiState.window)
            notice = Notice(
                kind: .ok,
                title: "统计数据已清空",
                detail: "路由器本地流量统计记录已清除。"
            )
        } catch {
            presentError(describe(error))
        }
    }

    private func parseSchedule(_ sections: [String: String]) -> ScheduleState {
        var state = ScheduleState()

        func splitUci(_ text: String) -> (values: [String: [String: String]], types: [String: String]) {
            var values: [String: [String: String]] = [:]
            var types: [String: String] = [:]
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count >= 2 else { continue }
                if parts.count == 2, let eq = parts[1].firstIndex(of: "=") {
                    let sec = String(parts[1][parts[1].startIndex..<eq])
                    let typ = String(parts[1][parts[1].index(after: eq)...])
                        .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                    types[sec] = typ
                    continue
                }
                guard let eq = parts[2].firstIndex(of: "=") else { continue }
                let sec = String(parts[1])
                let key = String(parts[2][parts[2].startIndex..<eq])
                let raw = String(parts[2][parts[2].index(after: eq)...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                values[sec, default: [:]][key] = raw
            }
            return (values, types)
        }

        func parseKV(_ text: String) -> [String: String] {
            var map: [String: String] = [:]
            for line in text.split(separator: "\n") {
                guard let eq = line.firstIndex(of: "=") else { continue }
                let key = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                map[key] = val
            }
            return map
        }

        func minutes(_ hStr: String?, _ mStr: String?, fallback: Int) -> Int {
            let h = min(max(Int(hStr ?? "") ?? (fallback / 60), 0), 23)
            let m = min(max(Int(mStr ?? "") ?? (fallback % 60), 0), 59)
            return h * 60 + m
        }

        func parseRange(_ keys: [String: String]?) -> TimerRange {
            let dict = keys ?? [:]
            return TimerRange(
                enabled: (dict["enable"] ?? "0") == "1",
                startMinutes: minutes(dict["turnon_hour"], dict["turnon_min"], fallback: 7 * 60),
                endMinutes: minutes(dict["turnoff_hour"], dict["turnoff_min"], fallback: 22 * 60),
                week: TimerWeek.parse(dict["week"])
            )
        }

        let nowLine = (sections["NOW"] ?? "")
            .split(separator: "\n")
            .map(String.init)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !nowLine.isEmpty {
            let parts = nowLine.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            state.routerTimeText = String(parts[0]).trimmingCharacters(in: .whitespaces)
            if parts.count > 1 {
                state.routerTimeZone = String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
        }

        let netMap = parseKV(sections["NET"] ?? "")
        let rawMode = (netMap["mode"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        state.routerMode = rawMode.isEmpty ? "router" : rawMode
        let lanIP = netMap["lan"] ?? ""
        let guestIP = netMap["guest"] ?? ""
        state.lanGuestConflict = !lanIP.isEmpty && lanIP == guestIP

        let hwMap = parseKV(sections["HW"] ?? "")
        state.ledAvailable = hwMap["led"] == "1"
        state.screenAvailable = hwMap["screen"] == "1"

        let timer = splitUci(sections["TIMER"] ?? "")
        let wireless = splitUci(sections["WIRELESS"] ?? "")
        let mloUci = splitUci(sections["MLO"] ?? "")

        let global = timer.values["global"] ?? [:]
        state.cronEnabled = (global["enable"] ?? "1") != "0"

        if let rebootKeys = timer.values["reboot"] {
            state.reboot = TimerRebootConfig(
                enabled: (rebootKeys["enable"] ?? "0") == "1",
                minutes: minutes(rebootKeys["hour"], rebootKeys["min"], fallback: 3 * 60),
                week: TimerWeek.parse(rebootKeys["week"])
            )
        }
        if let ledKeys = timer.values["led"] {
            state.led = parseRange(ledKeys)
        }
        if let screenKeys = timer.values["screen"] {
            state.screen = parseRange(screenKeys)
        }

        // 从 wireless 识别实际硬件频段（2G / 5G / 6G）
        var bands: [String] = []
        var deviceBand: [String: String] = [:]
        for (name, type) in wireless.types where type == "wifi-device" {
            guard let raw = wireless.values[name]?["band"] else { continue }
            let band = raw.uppercased()
            guard ["2G", "5G", "6G"].contains(band) else { continue }
            deviceBand[name] = band
            if !bands.contains(band) { bands.append(band) }
        }

        // 从 wireless 识别哪些频段存在可用的访客 AP 接口
        var guestAvailableBands: Set<String> = []
        var hasMloIface = false
        var hasMloGuestIface = false
        for (name, type) in wireless.types where type == "wifi-iface" {
            let keys = wireless.values[name] ?? [:]
            guard keys["mode"] == "ap" else { continue }
            let mldName = keys["mld"] ?? ""
            if !mldName.isEmpty {
                hasMloIface = true
                if keys["guest"] == "1" || keys["network"] == "guest" {
                    hasMloGuestIface = true
                }
                continue
            }
            if keys["guest"] == "1" || keys["network"] == "guest" {
                guard let dev = keys["device"], let band = deviceBand[dev] else { continue }
                let prefix = band.lowercased()
                let timerOn = timer.values["\(prefix)guestwifi"]?["enable"] == "1"
                if keys["init"] == "1" || keys["disabled"] != "1" || timerOn {
                    guestAvailableBands.insert(band)
                }
            }
        }

        // 探测 MLO（同时结合 wireless.mld0 与 /etc/config/mlo）
        let mldKeys = wireless.values["mld0"] ?? [:]
        let mloKeys = mloUci.values["mld0"] ?? [:]
        let mloIfaces = (mldKeys["iface"] ?? "").split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let mloEnabledOrInit = (mldKeys["disabled"] != "1")
            || (mldKeys["init"] == "1")
            || (mloKeys["init"] == "1")
            || (mloKeys["disabled"] == "0")
            || (timer.values["mldwifi"]?["enable"] == "1")
        if hasMloIface && (!mloIfaces.isEmpty || mldKeys["ssid"] != nil) && mloEnabledOrInit {
            bands.append("MLD")
            if hasMloGuestIface {
                guestAvailableBands.insert("MLD")
            }
        }

        bands.sort { scheduleBandRank($0) < scheduleBandRank($1) }

        state.wifiBands = bands.map { band in
            let prefix = band.lowercased()
            let mainKeys = timer.values["\(prefix)wifi"]
            let guestKeys = timer.values["\(prefix)guestwifi"]
            let powerKeys = timer.values["\(prefix)txpowerwifi"]

            let funcRaw = global["\(band)_func"] ?? mainKeys?["func"] ?? "turn_onoff"
            let mode: TimerWifiMode = (band != "MLD" && funcRaw == "power_switch") ? .powerSwitch : .turnOnOff

            var powerConfig = TimerPowerConfig()
            if let pk = powerKeys {
                powerConfig = TimerPowerConfig(
                    enabled: (pk["enable"] ?? "0") == "1",
                    switchMinutes: minutes(pk["switch_hour"], pk["switch_min"], fallback: 22 * 60),
                    restoreMinutes: minutes(pk["restore_hour"], pk["restore_min"], fallback: 7 * 60),
                    switchPower: TimerTxPower.parse(pk["switch_power"]),
                    restorePower: TimerTxPower.parse(pk["restore_power"]),
                    week: TimerWeek.parse(pk["week"])
                )
            }

            return TimerWifiBand(
                band: band,
                mode: mode,
                main: parseRange(mainKeys),
                guest: parseRange(guestKeys),
                power: powerConfig,
                guestAvailable: guestAvailableBands.contains(band)
            )
        }

        return state
    }

    private func scheduleBandRank(_ band: String) -> Int {
        switch band {
        case "6G": return 0
        case "5G": return 1
        case "2G": return 2
        case "MLD": return 3
        default: return 9
        }
    }

    // MARK: - Parsing

    private func parseOpenClashInfo(_ sections: [String: String],
                                    current: OpenClashInfo) -> OpenClashInfo {
        var info = current
        let state = firstLine(sections["OCSTATE"])
        // 没拿到状态段（通道忙、脚本被切断）就原样返回：默认值是 installed = false，
        // 一次读失败就会被当成「路由器上没装 OpenClash」，那是句假话。
        guard !state.isEmpty else { return info }
        ocStateLoaded = true
        info.installed = ["running", "stopped", "installed"].contains(state)
        info.running = state == "running"
        if !info.running {
            ocMetrics = OpenClashMetrics()
            ocPanelReachable = false
            lastOcUploadTotal = nil
            lastOcDownloadTotal = nil
            lastOcTotalDate = nil
        }
        info.mode = firstLine(sections["OCMODE"])
        if info.mode.isEmpty { info.mode = "rule" }
        info.config = (firstLine(sections["OCCONFIG"]) as NSString).lastPathComponent
        info.configs = (sections["OCCONFIGS"] ?? "")
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty }
        let port = Int(firstLine(sections["OCPORT"])) ?? 9090
        info.panelPort = port
        info.secret = firstLine(sections["OCSECRET"])
        if info.running && !ocPanelReachable {
            probeOpenClashPanelDirect(port: port, secret: info.secret)
        }
        info.dashboards = (sections["OCDIRS"] ?? "")
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty }
        var dash = firstLine(sections["OCDASH"]).lowercased()
        if dash.isEmpty || (!info.dashboards.isEmpty && !info.dashboards.contains(dash)) {
            dash = info.dashboards.first ?? "zashboard"
        }
        info.dashboard = dash
        info.panelURL = buildPanelURL(info)
        return info
    }

    /// 解析 `键|值` 形式的订阅列表。`.` 是一段的结束标记。
    private func parseSubscriptions(_ text: String) -> [ProxySubscription] {
        var result: [ProxySubscription] = []
        var current: ProxySubscription?
        var address: [String] = []
        var keywords: [String] = []
        var excludes: [String] = []
        var defaultExcludes: [String] = []

        func commit() {
            guard var sub = current else { return }
            sub.address = address.joined(separator: "\n")
            sub.keywords = keywords
            sub.excludeKeywords = excludes
            sub.defaultExcludeKeywords = defaultExcludes
            if sub.ua.isEmpty { sub.ua = "clash-verge/v2.4.5" }
            if !sub.name.isEmpty { result.append(sub) }
            current = nil
            address = []
            keywords = []
            excludes = []
            defaultExcludes = []
        }

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line == "." { commit(); continue }
            guard let bar = line.firstIndex(of: "|") else { continue }
            let key = String(line[line.startIndex..<bar])
            let value = String(line[line.index(after: bar)...])
            switch key {
            case "S":
                commit()
                current = ProxySubscription(id: value, name: "", address: "",
                                            ua: "", enabled: true, updatedAt: nil)
            case "N":
                current?.name = value
            case "E":
                // 没写过这个键的段按「启用」算，和 LuCI 的默认值一致。
                current?.enabled = (value != "0")
            case "U":
                current?.ua = value
            case "A":
                if !value.isEmpty { address.append(value) }
            case "K":
                if !value.isEmpty { keywords.append(value) }
            case "X":
                if !value.isEmpty { excludes.append(value) }
            case "D":
                for tok in value.split(whereSeparator: \.isWhitespace) {
                    let s = String(tok)
                    let normalized: String = switch s.lowercased() {
                    case "expire", "到期": "到期"
                    case "traffic", "流量": "流量"
                    case "plan", "套餐": "套餐"
                    case "official", "官网": "官网"
                    default: s
                    }
                    if !normalized.isEmpty && !defaultExcludes.contains(normalized) {
                        defaultExcludes.append(normalized)
                    }
                }
            case "T":
                current?.updatedAt = Double(value).map { Date(timeIntervalSince1970: $0) }
            default:
                break
            }
        }
        commit()
        return result
    }

    /// 一次订阅下载的结果。`ok` 认的是 `openclash.sh` 的 exit_code——
    /// 它最后那行 `exit $exit_code` 就是给 LuCI 判断成败用的，我们照抄同一套标准。
    private struct SubscriptionDownload {
        var ok = false
        var noChange = false
        var reason = ""
    }

    private func parseSubscriptionDownload(_ output: String) -> SubscriptionDownload {
        let sections = parseSections(output)
        func section(_ key: String) -> String {
            (sections[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let code = section("RC")
        let ocLog = section("OCLOG")
        let subLog = section("SUBLOG")
        if code == "0" {
            return SubscriptionDownload(ok: true, noChange: ocLog.contains("No Change"))
        }
        return SubscriptionDownload(ok: false, noChange: false,
                                    reason: subscriptionFailureReason(ocLog, subLog, code: code))
    }

    /// 把 OpenClash 的日志翻译成一句人话。
    ///
    /// 这些话都是 `openclash.sh` 里写死的：
    /// - `Unable To Parse Config File` / `Format Validation Failed` → 下载回来的不是 Clash 配置；
    /// - `Has No Proxy Field` → YAML 能读但没有 `proxies`，说明是普通订阅链接没转换；
    /// - `Subscribed Failed` / `Update Error` → 连不上地址或被机场拒；
    /// - `Tested Failed` → 校验配置时内核报错。
    /// 认不出来就把日志最后两行原样贴出来，别再让用户猜。
    private func subscriptionFailureReason(_ ocLog: String, _ subLog: String, code: String) -> String {
        let text = (ocLog + "\n" + subLog).lowercased()
        if code == "127" {
            return "没在这台路由器上找到 OpenClash 的更新脚本"
        }
        if text.contains("unable to parse config file") || text.contains("format validation failed") {
            return "地址返回的不是 Clash 配置（YAML 解析失败），这条多半要在网页后台打开「订阅转换」"
        }
        if text.contains("has no proxy field") {
            return "配置里没有 proxies 字段，订阅链接需要先转换"
        }
        if text.contains("ruby works abnormally") {
            return "路由器缺 ruby 库，配置校验没跑起来"
        }
        if text.contains("tested failed") {
            return "内核校验配置没通过：" + tailLines(ocLog, 2)
        }
        if text.contains("subscribed failed") || text.contains("update error") {
            return "下载失败：路由器连不上这个地址，或被机场拒绝（UA / 证书）"
        }
        let tail = tailLines(ocLog + "\n" + subLog, 3)
        return tail.isEmpty ? "脚本返回 \(code)，日志里没有更多信息"
                            : "脚本返回 \(code)：\(tail)"
    }

    /// 取最后几行非空内容，用「 / 」连起来，塞进提示条时不会撑成一长条。
    private func tailLines(_ text: String, _ count: Int) -> String {
        let lines = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.suffix(count).joined(separator: " / ")
    }

    private func buildPanelURL(_ info: OpenClashInfo) -> URL? {
        guard let profile = currentProfile else { return nil }
        let base = "http://\(profile.host):\(info.panelPort)/ui/\(info.dashboard)"
        let host = profile.host.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? profile.host
        let secret = info.secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let secretPart = secret.isEmpty ? "" : "&secret=\(secret)"
        switch info.dashboard {
        case "yacd":
            return URL(string: "\(base)/?hostname=\(host)&port=\(info.panelPort)\(secretPart)")
        case "dashboard":
            return URL(string: "\(base)/#/?host=\(host)&port=\(info.panelPort)\(secretPart)")
        case "zashboard", "metacubexd":
            return URL(string: "\(base)/#/setup?hostname=\(host)&port=\(info.panelPort)\(secretPart)")
        default:
            return URL(string: base + "/")
        }
    }

    /// CPU 占用率 = 两次 /proc/stat 的增量比。
    ///
    /// 关键在于**窗口长度**：切页、手动刷新、重连都会插进来一轮采集，两次读数
    /// 可能只隔几十毫秒。那个窗口里随便一点中断就能算出 80%~100%，于是「点一下
    /// 概览，CPU 就飙到 100%」——数字是量出来的噪声，不是路由器真的忙。
    /// 这里要求窗口至少 0.8 秒，太短的这一拍直接丢掉且不动基线，
    /// 下一拍仍然按一个完整间隔来算，读数就稳定了。
    private func updateCPU(_ text: String, into stats: inout OverviewStats) {
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("cpu ") }) else { return }
        let values = line.split(separator: " ").dropFirst().compactMap { Double($0) }
        guard values.count >= 4 else { return }
        let total = values.prefix(8).reduce(0, +)
        let idle = values[3] + (values.count > 4 ? values[4] : 0)
        let now = Date()
        if let lastTotal = lastCpuTotal, let lastIdle = lastCpuIdle, let lastDate = lastCpuDate {
            let elapsed = now.timeIntervalSince(lastDate)
            guard elapsed >= 0.8 else { return }
            let deltaTotal = total - lastTotal
            let deltaIdle = idle - lastIdle
            if deltaTotal > 0 {
                stats.cpu = max(0, min(100, (deltaTotal - deltaIdle) / deltaTotal * 100))
            }
        }
        lastCpuTotal = total
        lastCpuIdle = idle
        lastCpuDate = now
    }

    private func updateMemory(_ text: String, into stats: inout OverviewStats) {
        var total: UInt64 = 0
        var available: UInt64 = 0
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 2 else { continue }
            if parts[0] == "MemTotal:" { total = (UInt64(parts[1]) ?? 0) * 1024 }
            if parts[0] == "MemAvailable:" { available = (UInt64(parts[1]) ?? 0) * 1024 }
        }
        stats.memoryTotal = total
        stats.memoryUsed = total > available ? total - available : 0
    }

    private func updateFlash(_ text: String) {
        var hwTotal: UInt64 = 0
        var romTotal: UInt64 = 0
        var romUsed: UInt64 = 0
        var fsTotal: UInt64 = 0
        var fsUsed: UInt64 = 0
        var fsAvail: UInt64 = 0

        for line in text.split(separator: "\n") {
            let fields = splitFields(line)
            switch fields.first ?? "" {
            case "HW" where fields.count >= 2:
                let parsed = parseHardwareFlashBytes(fields.dropFirst().joined())
                if parsed >= 1024 * 1024 {
                    hwTotal = parsed
                }
            case "ROM" where fields.count >= 3:
                romTotal = (UInt64(fields[1]) ?? 0) * 1024
                romUsed = (UInt64(fields[2]) ?? 0) * 1024
            case "ROOT" where fields.count >= 4:
                fsTotal = (UInt64(fields[1]) ?? 0) * 1024
                fsUsed = (UInt64(fields[2]) ?? 0) * 1024
                fsAvail = (UInt64(fields[3]) ?? 0) * 1024
            default:
                break
            }
        }

        // 没有 overlay 的纯只读固件（少见）：df / 和 df /rom 报的是同一个 squashfs，
        // 直接相加会把固件算两遍，认出来就只留一份。
        if fsTotal > 0, fsTotal == romTotal, fsUsed == romUsed {
            fsUsed = 0
            fsAvail = 0
        }

        if hwTotal > 0 {
            // 对齐 GL.iNet 官方 FlashCard 与后端 system.get_status 算法：
            // 物理总容量来自 /proc/gl-hw-info/flash_size（例如 512 MB = 536870912）；
            // 应用已用取 `/` 分区已用，可用空间取 `/` 分区剩余，其余差值归为系统（内核+只读固件+引导），
            // 保证 系统 + 应用 + 可用 == 物理总容量（如 174.2 + 106.6 + 231.2 = 512 MB）。
            let app = min(hwTotal, fsUsed)
            let remainAfterApp = hwTotal - app
            let avail = min(remainAfterApp, fsAvail)
            let sys = remainAfterApp - avail
            let nextFlash = FlashInfo(
                total: hwTotal,
                systemUsed: sys,
                appUsed: app,
                available: avail
            )
            if nextFlash != flashInfo { flashInfo = nextFlash }
            return
        }

        let used = romUsed &+ fsUsed
        // 兜底（非 GL 固件无 /proc/gl-hw-info/flash_size 时）：按只读固件 + 可写分区计算。
        var capacity = used &+ fsAvail
        if capacity == 0 {
            // 两个 df 都没读到内容：退回只读固件自身的容量，总比显示 0 强。
            capacity = romTotal &+ fsTotal
        }
        guard capacity > 0 else { return }
        if capacity < used { capacity = used }

        let nextFlash = FlashInfo(
            total: capacity,
            systemUsed: romUsed,
            appUsed: fsUsed,
            available: capacity > used ? capacity - used : 0
        )
        if nextFlash != flashInfo { flashInfo = nextFlash }
    }

    /// 解析 `/proc/gl-hw-info/flash_size` 等硬件节点输出的容量字符串。
    /// GL 固件常返回 `"512MB"` / `"512"`（以 MB 为单位）或字节整数（如 `"536870912"`）。
    private func parseHardwareFlashBytes(_ raw: String) -> UInt64 {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleaned.isEmpty else { return 0 }

        var numberText = ""
        var unitText = ""
        var sawDigit = false
        for ch in cleaned {
            if unitText.isEmpty && ((ch >= "0" && ch <= "9") || ch == ".") {
                numberText.append(ch)
                if ch >= "0" && ch <= "9" { sawDigit = true }
            } else if ch != " " && ch != "\t" {
                unitText.append(ch)
            }
        }
        guard sawDigit, let value = Double(numberText), value > 0 else { return 0 }

        let multiplier: Double
        if unitText.contains("T") {
            multiplier = 1024 * 1024 * 1024 * 1024
        } else if unitText.contains("G") {
            multiplier = 1024 * 1024 * 1024
        } else if unitText.contains("M") {
            multiplier = 1024 * 1024
        } else if unitText.contains("K") {
            multiplier = 1024
        } else if value < 1_048_576 {
            multiplier = 1024 * 1024
        } else {
            multiplier = 1
        }
        return UInt64((value * multiplier).rounded())
    }

    private func updateNetwork(_ text: String, into stats: inout OverviewStats) {
        guard !stats.wanDevice.isEmpty else { return }
        for line in text.split(separator: "\n") {
            let trimmed = String(line).trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(stats.wanDevice + ":") else { continue }
            let numbers = trimmed.split(separator: ":").dropFirst().joined()
                .split(separator: " ").compactMap { Double($0) }
            guard numbers.count >= 9 else { return }
            let rx = numbers[0]
            let tx = numbers[8]
            let now = Date()
            if let lastRx, let lastTx, let lastNetDate {
                let elapsed = now.timeIntervalSince(lastNetDate)
                // 和 CPU 同理：窗口太短算出来的速度是抖动，直接跳过这一拍。
                guard elapsed >= 0.5 else { return }
                stats.download = max(0, (rx - lastRx) / elapsed)
                stats.upload = max(0, (tx - lastTx) / elapsed)
                stats.sessionDownload += max(0, rx - lastRx)
                stats.sessionUpload += max(0, tx - lastTx)
            }
            lastRx = rx
            lastTx = tx
            lastNetDate = now
            return
        }
    }

    private func updateSensors(temp: String, fan: String, pwm: String, into stats: inout OverviewStats) {
        // `TC` 是风扇插件自己读的那颗（`/proc/gl-hw-info/temperature` 指向的
        // cpu-thermal），`T` 是其余所有温区。概览这块「温度」和风扇页必须是同一个
        // 数——v3.1.1 及以前这里只取 `max()`，而这台机器 eth2p5g 的温度常年比 CPU
        // 高 1 度，于是概览 59.8、风扇页 59.2，差着一点点但看着像两个传感器。
        var cpuTemp: Double?
        var temps: [Double] = []
        for line in temp.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let raw = Double(parts[1]) else { continue }
            let value = raw > 1000 ? raw / 1000 : raw
            // 显式转成 String 再 switch：`parts[0]` 是 Substring，本机没有编译器，
            // 与其赌字面量推断，不如老老实实转一次（这个工程被 Substring 坑过一次）。
            switch String(parts[0]) {
            case "TC": if value > 0 { cpuTemp = value }
            case "T": temps.append(value)
            default: break
            }
        }
        if let value = cpuTemp ?? temps.max(), value > 0 { stats.temperature = value }

        let fans = fan.split(separator: "\n").compactMap { line -> Double? in
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "F" else { return nil }
            return Double(parts[1])
        }
        // **0 必须收下来**（v3.1.2，用户截图「风扇静止却显示 952 RPM」）。
        // 停转 `pwm=0` 时 `fan*_input` 确实回 0（固件 4.11.0 实测：写 0% 后
        // 一秒内归零），可这里原来写的是 `value > 0`，0 被当成「没读到」丢掉，
        // 于是最后一拍的非零转速永远留在卡片上——左下角写着「静止」，
        // 右边却一直显示 952 RPM，风扇页那边的 `fan.rpm` 反而是 0，两处还对不上。
        // 空段（这一次真没读到）仍然不动，只是不再把 0 当无效值。
        if let value = fans.max() { stats.fanRPM = value }
        if let value = parseFanPWM(pwm) { stats.fanPWM = value }
    }

    /// 设备列表 = DHCP 租约（名字）+ 三张表（在线）。
    ///
    /// 以前只看租约，于是「租出去过」被当成「还连着」：设备关机、平板带走、
    /// 手机换网，租约还在 12 小时，列表就一直显示在线，标题还写着「N 台在线」。
    /// 现在每台设备都要在 ARP / 邻居表 / WiFi 关联表里找到活口才算在线，
    /// 在线的排前面，离线的沉到下面。
    private func updateDevices(_ sections: [String: String]) {
        let reachable = parseReachability(neigh: sections["NEIGH"] ?? "",
                                         arp: sections["ARP"] ?? "",
                                         sta: sections["STA"] ?? "")

        var result: [DeviceInfo] = []
        for line in (sections["LEASES"] ?? "").split(separator: "\n") {
            let fields = splitFields(line)
            guard fields.count >= 4 else { continue }
            let ip = fields[2]
            let mac = fields[1].lowercased()
            // 有些固件把「永久租约」的 MAC 写成全零，这种行没有意义。
            guard !mac.isEmpty, mac != "00:00:00:00:00:00" else { continue }
            result.append(DeviceInfo(
                ip: ip,
                mac: fields[1],
                name: fields[3] == "*" ? ip : fields[3],
                online: reachable.ips.contains(ip) || reachable.macs.contains(mac)
            ))
        }

        // 在线优先，同组内按 IP 末段数字排，192.168.8.9 排在 .100 前面。
        // 「全部设备」都从同一个位置开始滚，比按租约文件顺序（谁先连谁在前）好找。
        trackOffline(result)
        result.sort { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online }
            return ipTail(lhs.ip) < ipTail(rhs.ip)
        }
        allDevices = result
        applyDeviceVisibility()
    }

    /// 维护「离线多久了」，够久就自动删掉；设备重新上线则撤销隐藏。
    ///
    /// 计时存本机（不是内存），这样 App 关掉再打开不会把已经离线三小时的设备
    /// 重新算成「刚离线」，自动清理的规则才说得通。
    private func trackOffline(_ current: [DeviceInfo]) {
        let now = Date()
        var present = Set<String>()
        var dirty = false

        for device in current {
            let key = aliasKey(device)
            present.insert(key)
            if device.online {
                if offlineSince.removeValue(forKey: key) != nil { dirty = true }
                // 设备真回来了就撤销隐藏——不需要用户再去某个设置里「恢复」。
                if hiddenDeviceKeys.removeValue(forKey: key) != nil { dirty = true }
            } else if offlineSince[key] == nil {
                offlineSince[key] = now
                dirty = true
            }
        }

        // 租约已经消失的（换了 IP、路由器重启过），计时也别留着占地方。
        let before = offlineSince.count
        offlineSince = offlineSince.filter { present.contains($0.key) }
        if offlineSince.count != before { dirty = true }

        if autoRemoveOffline {
            let limit = TimeInterval(max(1, offlineRemoveMinutes) * 60)
            for (key, since) in offlineSince where now.timeIntervalSince(since) >= limit {
                if hiddenDeviceKeys[key] == nil {
                    hiddenDeviceKeys[key] = now
                    dirty = true
                }
            }
        }

        if dirty { saveHiddenDevices() }
    }

    /// 从 IP 里取末段数字用于排序；解析不出来就排在最后。
    private func ipTail(_ ip: String) -> Int {
        guard let last = ip.split(separator: ".").last else { return .max }
        return Int(last) ?? .max
    }

    /// 哪些 IP / MAC 此刻真的在线。
    private struct Reachability {
        var ips: Set<String> = []
        var macs: Set<String> = []
    }

    private func parseReachability(neigh: String, arp: String, sta: String) -> Reachability {
        var result = Reachability()

        // WiFi 关联表：station dump 只列出真正握手的客户端，最硬的证据。
        for line in sta.split(separator: "\n") {
            let mac = String(line).trimmingCharacters(in: .whitespaces).lowercased()
            if mac.count == 17 { result.macs.insert(mac) }
        }

        // 邻居表状态：REACHABLE 是内核刚刚确认过的，DELAY / PROBE 是正在确认；
        // STALE 只表示「以前通过、最近没流量」，离线设备最常见的残留就是它，
        // 所以一律不算在线。FAILED / INCOMPLETE 更不算。
        var sawNeigh = false
        for line in neigh.split(separator: "\n") {
            let fields = splitFields(line)
            guard let ip = fields.first, let state = fields.last else { continue }
            sawNeigh = true
            guard ["REACHABLE", "DELAY", "PROBE"].contains(state) else { continue }
            result.ips.insert(ip)
            if let idx = fields.firstIndex(of: "lladdr"), idx + 1 < fields.count {
                result.macs.insert(fields[idx + 1].lowercased())
            }
        }

        // 没有 iproute2 的固件：退回 /proc/net/arp，Flags 为 0x2 表示条目完整。
        // 这条路拿不到状态，STALE 残留会误判为在线，但总比「全员在线」准。
        if !sawNeigh {
            for line in arp.split(separator: "\n").dropFirst() {
                let fields = splitFields(line)
                guard fields.count >= 4, fields[2] != "0x0" else { continue }
                result.ips.insert(fields[0])
                result.macs.insert(fields[3].lowercased())
            }
        }
        return result
    }

    private func updateCoreCPU(_ sections: [String: String], into value: inout OpenClashMetrics) {
        let pid = firstLine(sections["OCPID"])
        let stat = sections["OCSTAT"] ?? ""
        let sys = sections["SYSTAT"] ?? ""
        guard let procTicks = parseProcTicks(stat), let total = parseTotalTicks(sys) else { return }
        if pid != lastOcPid {
            lastOcPid = pid
            lastOcTicks = nil
            lastOcTotal = nil
        }
        if let lastTicks = lastOcTicks, let lastTotal = lastOcTotal,
           total > lastTotal, procTicks >= lastTicks {
            value.cpu = max(0, (procTicks - lastTicks) / (total - lastTotal) * 100)
        }
        lastOcTicks = procTicks
        lastOcTotal = total
    }

    private func parseVmRSS(_ status: String) -> UInt64 {
        for line in status.split(separator: "\n") where line.hasPrefix("VmRSS:") {
            let parts = line.split(separator: " ")
            if parts.count >= 2 { return (UInt64(parts[1]) ?? 0) * 1024 }
        }
        return 0
    }

    private func parseProcTicks(_ stat: String) -> Double? {
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let rest = stat[stat.index(after: close)...].split(separator: " ")
        guard rest.count >= 13 else { return nil }
        return (Double(rest[11]) ?? 0) + (Double(rest[12]) ?? 0)
    }

    private func parseTotalTicks(_ stat: String) -> Double? {
        guard let line = stat.split(separator: "\n").first else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count >= 5 else { return nil }
        return fields.dropFirst().prefix(8).compactMap { Double($0) }.reduce(0, +)
    }

    /// WAN 口取自 /proc/net/route：Destination 为 00000000 的那行就是默认路由，
    /// 比每次 `ip route show default` 便宜得多。也兼容 `ip route` 的 "dev X" 形式。
    private func parseWanDevice(_ route: String) -> String {
        if let range = route.range(of: "dev ") {
            let value = route[range.upperBound...].split(separator: " ").first.map(String.init) ?? ""
            if !value.isEmpty { return value }
        }
        for line in route.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 2, fields[0] != "Iface" else { continue }
            if fields[1] == "00000000" { return fields[0] }
        }
        return ""
    }

    private func parseRelease(_ text: String) -> String {
        for line in text.split(separator: "\n") {
            if line.contains("DISTRIB_DESCRIPTION") || line.contains("PRETTY_NAME") {
                let value = (line.split(separator: "=", maxSplits: 1).last.map(String.init) ?? "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                if !value.isEmpty { return value }
            }
        }
        return ""
    }

    private func appendHistory() {
        history.append(HistoryPoint(
            date: Date(),
            download: stats.download,
            upload: stats.upload
        ))
        if history.count > 40 { history.removeFirst(history.count - 40) }
    }

    var memoryFraction: Double {
        stats.memoryTotal > 0 ? Double(stats.memoryUsed) / Double(stats.memoryTotal) : 0
    }

    private func parseSections(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var key: String?
        for line in raw.replacingOccurrences(of: "\r", with: "").split(
            separator: "\n", omittingEmptySubsequences: false
        ) {
            if line.hasPrefix("@@") {
                // 标记行可能是 `@@KEY`，也可能是 `@@KEY 值` 或 `@@AP ra0`（键里带空格）。
                // 整行原样当键**必须保留**（`sections["AP ra0"]` 就是这么查的），
                // 但 `echo @@DONE ok` 这种「键 + 值」的写法还要能用 `sections["DONE"]`
                // 查到——以前整行都当键，于是所有 `sections["DONE"]` 检查永远失败，
                // 改名 / 阻止入网 / 固定地址 / 设备类型全误报「路由器没有回应」：
                // 明明写进去了，却弹错并把值回退（2026-11-16 实机）。
                let body = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                key = body
                result[body] = ""
                if let space = body.firstIndex(of: " ") {
                    let head = String(body[body.startIndex..<space])
                    let rest = String(body[body.index(after: space)...])
                    result[head, default: ""] += rest + "\n"
                }
            } else if let key {
                result[key, default: ""] += String(line) + "\n"
            }
        }
        return result
    }

    private func firstLine(_ text: String?) -> String {
        guard let text else { return "" }
        return text.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
    }

    /// 取一段文本里的 JSON 对象。
    ///
    /// 内核的 /traffic 是**流式**接口：每秒吐一行 `{"up":…,"down":…}` 并且不断开连接，
    /// 所以一次读回来常常是多个对象首尾相接。旧版直接「第一个 `{` 到最后一个 `}`」取下标，
    /// 拼出来的字符串必然是非法 JSON，解析永远失败——实时流量于是一直停在 0。
    /// 这里改成按大括号配对（跳过字符串里的括号）切出每个对象，取最后一个能解析的，
    /// 也就是最新的那个；单对象、带前后杂字符的情况一样能处理。
    private func json(_ text: String?) -> [String: Any]? {
        guard let text, text.contains("{") else { return nil }
        if let object = decodeJSON(text) { return object }
        var depth = 0
        var start: String.Index?
        var inString = false
        var escaped = false
        var latest: [String: Any]?
        for index in text.indices {
            let char = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
                continue
            }
            switch char {
            case "\"":
                inString = true
            case "{":
                if depth == 0 { start = index }
                depth += 1
            case "}":
                if depth > 0 {
                    depth -= 1
                    if depth == 0, let start,
                       let object = decodeJSON(String(text[start...index])) {
                        latest = object
                    }
                }
            default:
                break
            }
        }
        return latest
    }

    private func decodeJSON(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        return object as? [String: Any]
    }

    // MARK: - Persistence

    private func loadProfiles() {
        guard let data = UserDefaults.standard.data(forKey: "profiles"),
              let decoded = try? JSONDecoder().decode([RouterProfile].self, from: data) else {
            return
        }
        // v3.6.3 迁移：老配置只有一个「网页端口」，那是唯一能让按钮打开的一页。
        // GL 固件的 80 是官方后台，所以把这个值搬去 `officialPort`（保持「点按钮
        // 打开的就是原来那一页」），LuCI 回到默认 8080。只搬一次：搬完
        // `officialPort` 就有值了，下次启动这条分支不再命中。
        // v3.8.2：加 `portsExplicit != true` 保护，避免用户在新版刻意清空官方端口并只留
        // LuCI 端口后，下次启动被误当作老配置迁移到官方端口。
        var migrated = false
        profiles = decoded.map { stored in
            guard stored.portsExplicit != true,
                  stored.officialPort == nil,
                  let legacy = stored.webPort else { return stored }
            var moved = stored
            moved.officialPort = (1...65535).contains(legacy) ? legacy : 80
            moved.webPort = nil
            migrated = true
            return moved
        }
        if let raw = UserDefaults.standard.string(forKey: "currentProfileID"),
           let id = UUID(uuidString: raw) {
            currentProfileID = id
        }
        if currentProfileID == nil { currentProfileID = profiles.first?.id }
        if migrated { saveProfiles() }
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: "profiles")
        }
        UserDefaults.standard.set(currentProfileID?.uuidString, forKey: "currentProfileID")
    }

    private func loadModules() {
        if let raw = UserDefaults.standard.stringArray(forKey: "moduleOrder") {
            let values = raw.compactMap(OverviewModule.init(rawValue:))
            if !values.isEmpty { moduleOrder = values }
        }
        let hidden = UserDefaults.standard.stringArray(forKey: "hiddenModules") ?? []
        hiddenModules = Set(hidden.compactMap(OverviewModule.init(rawValue:)))
        // 旧配置里可能有已被删掉的模块（v1.27 把「资源占用」并进了「硬件状态」），
        // compactMap 时已经丢掉；新版新增的模块直接补在末尾。
        for module in OverviewModule.allCases where !moduleOrder.contains(module) {
            moduleOrder.append(module)
        }
    }

    private func saveModules() {
        UserDefaults.standard.set(moduleOrder.map(\.rawValue), forKey: "moduleOrder")
        UserDefaults.standard.set(hiddenModules.map(\.rawValue), forKey: "hiddenModules")
    }
}

// MARK: - Commands

private extension AppModel {
    /// 让路由器以最低调度优先级执行这段脚本。监控不该跟转发、防火墙、
    /// OpenClash 抢 CPU；万一固件里没有 nice，就退回普通执行，不影响功能。
    ///
    /// **正文只能出现一次（v3.1.12）**。以前写成
    /// `if …; then nice -n 19 sh -c '<body>'; else sh -c '<body>'; fi`
    /// ——同一段脚本在 then/else 里各嵌一遍，送到路由器上的字节数直接翻倍。
    /// 单引号转义还会让每个 `'` 变 4 B，于是 network 那段 3924 B 的正文膨胀成
    /// **8177 B**，离 dropbear 的 9000 只剩 800 出头：那一页再多一个字段就是
    /// 整页空白（v2.9.2 的死法）。现在把 nice 前缀放进变量，正文只写一次，
    /// 同一条命令降到约 4120 B，余量回到 4800。
    /// 变量必须用 `${N:-}` 而不是 `$N`：没 nice 时 N 是空的，`${N:-}` 让整句
    /// 退化成 `sh -c '…'`，而 `$N sh -c` 会报错。
    func lowPriority(_ script: String) -> String {
        let body = script
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "'", with: "'\\''")
        return "command -v nice >/dev/null 2>&1 && N='nice -n 19'; ${N:-} sh -c '\(body)'"
    }

    /// 连接后取一次静态信息。
    /// OpenClash 的运行状态改由 pidof 判断：`/etc/init.d/openclash status`
    /// 在部分固件里会 source 一整套 shell 函数、甚至去列防火墙规则，
    /// 弱 CPU 上这是最容易被忽略的一次高开销调用。
    var infoCommand: String {
        lowPriority("""
        echo @@MODEL; cat /tmp/sysinfo/model 2>/dev/null
        echo @@HOST; cat /proc/sys/kernel/hostname 2>/dev/null
        echo @@GLVER; cat /etc/glversion 2>/dev/null
        echo @@RELEASE; cat /etc/openwrt_release 2>/dev/null
        echo @@KERNEL; uname -r 2>/dev/null
        echo @@ARCH; uname -m 2>/dev/null
        echo @@CPUCORES; awk '/^processor/{n++} END{print n+0}' /proc/cpuinfo 2>/dev/null
        echo @@UPTIME; cat /proc/uptime 2>/dev/null
        echo @@LOAD; cat /proc/loadavg 2>/dev/null
        echo @@ROUTE; cat /proc/net/route 2>/dev/null
        echo @@OCSTATE
        set -- $(pidof clash clash_meta clash_tun clash_lite mihomo 2>/dev/null); OCPID=$1
        if [ -n "$OCPID" ]; then echo running
        elif [ -d /usr/share/openclash ] || [ -x /etc/init.d/openclash ]; then echo stopped
        else echo missing; fi
        echo @@OCPID; echo "$OCPID"
        echo @@OCMODE; uci -q get openclash.config.proxy_mode 2>/dev/null
        echo @@OCCONFIG; uci -q get openclash.config.config_path 2>/dev/null
        echo @@OCCONFIGS; ls /etc/openclash/config/*.yaml /etc/openclash/config/*.yml 2>/dev/null | xargs -n1 basename 2>/dev/null
        echo @@OCPORT; p=$(uci -q get openclash.config.cn_port 2>/dev/null); [ -n "$p" ] || p=9090; echo "$p"
        echo @@OCSECRET; uci -q get openclash.config.dashboard_password 2>/dev/null
        echo @@OCDASH; uci -q get openclash.config.default_dashboard 2>/dev/null
        echo @@OCDIRS; for d in zashboard metacubexd yacd dashboard; do [ -d "/usr/share/openclash/ui/$d" ] && echo "$d"; done
        echo @@DPI; [ -f /usr/lib/oui-httpd/rpc/flow_statistics ] && echo 1 || echo 0
        echo @@DPIEN; uci -q get gl_dpi_flow_statistics.global.enable 2>/dev/null || echo 0
        true
        """)
    }

    /// 风扇状态：一次取回插件配置、温度、转速、PWM 和两个服务的运行情况。
    ///
    /// `/proc/gl-hw-info/temperature` 和 `/proc/gl-hw-info/fan` 里**装的是路径提示，
    /// 不是数值**（4.11.0 实测分别是 `/sys/devices/…/thermal_zone0/temp` 和
    /// `hwmon0 cooling_device0`）。原来直接把这两个文件 `cat` 进温度段/转速段，
    /// 靠 `firstNumber` 跳过非数字行才没出错——这里改成**照着提示解出真文件再读**，
    /// 顺便补上插件自己也会看的 `/proc/gl-hw-info/fan_speed`（有些 GL-MT 机型没有
    /// hwmon 转速文件，只有这个）。
    ///
    /// 还有一处坑：`/proc/gl-hw-info/fan` 提示的 `hwmon0` 在这台机器上是 cpu_thermal，
    /// **根本没有 fan 输入**，真正的转速在 `hwmon3`（`pwmfan`）。所以转速这里只认
    /// `hwmon*/fan*_input` 全扫，不照着提示取单个目录。
    ///
    /// **守护进程的判断必须用 `ps w`**（v3.1.1，2026-11-16 用户截图「一直显示守护未运行」）：
    /// BusyBox 的 `ps` 在没有 tty 时按 **80 列**截断命令行，守护进程的
    /// `/bin/sh /usr/sbin/gl-fanctrl-daemon` 正好被切在 `…-daemo`（少最后一个 `n`），
    /// 于是 `grep gl-fanctrl-daemon` 永远不中，界面就一直报「守护进程未运行」——
    /// 而 `ps` 第 11516 号进程明明还在跑（固件 4.11.0 实测）。
    /// `ps w`（wide）不截断；后面那个不带 `w` 的再兜一层，防某些固件的 `ps` 不认这个参数。
    var fanStatusCommand: String {
        """
        echo @@FANCTRL
        if [ -f /etc/config/gl_fanctrl ]; then echo installed; uci -q show gl_fanctrl 2>/dev/null; else echo missing; fi
        echo @@GLFAN
        if [ -f /etc/config/glfan ]; then echo supported; uci -q show glfan 2>/dev/null; else echo unsupported; fi
        echo @@FANTEMP
        p=$(sed -n 1p /proc/gl-hw-info/temperature 2>/dev/null)
        if [ -n "$p" ] && [ -r "$p" ]; then read -r v < "$p"; echo "$v"
        else
          for f in /sys/class/thermal/thermal_zone*/temp; do
            if [ -r "$f" ]; then read -r v < "$f"; echo "$v"; break; fi
          done
        fi
        echo @@FANRPM
        if [ -r /proc/gl-hw-info/fan_speed ]; then read -r v < /proc/gl-hw-info/fan_speed; echo "$v"
        else
          for f in /sys/class/hwmon/hwmon*/fan*_input; do
            if [ -r "$f" ]; then read -r v < "$f"; echo "$v"; break; fi
          done
        fi
        echo @@FANPWM
        for d in /sys/class/thermal/cooling_device*; do
          if [ -r "$d/cur_state" ]; then
            read -r t < "$d/type" 2>/dev/null || t=""
            read -r c < "$d/cur_state" 2>/dev/null || c=""
            read -r m < "$d/max_state" 2>/dev/null || m=""
            echo "$t $c $m"
          fi
        done
        echo @@FANSVC
        if pgrep -f "gl-fanctrl-daemon" >/dev/null 2>&1 || ps w 2>/dev/null | grep -q "[g]l-fanctrl-daemon"; then echo plugin=1; else echo plugin=0; fi
        if pidof gl_fan >/dev/null 2>&1 || ps w 2>/dev/null | grep -q "[/]usr/bin/gl_fan"; then echo official=1; else echo official=0; fi
        true
        """
    }

    /// 面板轮询用的轻量版：只有温度、转速、PWM、守护进程，没有 `uci show`。
    ///
    /// 配置那一段一天也变不了一次，没必要每 2 秒搬十几行回来；
    /// 探测路径和 `fanStatusCommand` 保持一致，两个口子读数才不会打架。
    var fanRuntimeCommand: String {
        lowPriority("""
        echo @@FANTEMP
        p=$(sed -n 1p /proc/gl-hw-info/temperature 2>/dev/null)
        if [ -n "$p" ] && [ -r "$p" ]; then read -r v < "$p"; echo "$v"
        else
          for f in /sys/class/thermal/thermal_zone*/temp; do
            if [ -r "$f" ]; then read -r v < "$f"; echo "$v"; break; fi
          done
        fi
        echo @@FANRPM
        if [ -r /proc/gl-hw-info/fan_speed ]; then read -r v < /proc/gl-hw-info/fan_speed; echo "$v"
        else
          for f in /sys/class/hwmon/hwmon*/fan*_input; do
            if [ -r "$f" ]; then read -r v < "$f"; echo "$v"; break; fi
          done
        fi
        echo @@FANPWM
        for d in /sys/class/thermal/cooling_device*; do
          if [ -r "$d/cur_state" ]; then
            read -r t < "$d/type" 2>/dev/null || t=""
            read -r c < "$d/cur_state" 2>/dev/null || c=""
            read -r m < "$d/max_state" 2>/dev/null || m=""
            echo "$t $c $m"
          fi
        done
        echo @@FANSVC
        if pgrep -f "gl-fanctrl-daemon" >/dev/null 2>&1 || ps w 2>/dev/null | grep -q "[g]l-fanctrl-daemon"; then echo plugin=1; else echo plugin=0; fi
        if pidof gl_fan >/dev/null 2>&1 || ps w 2>/dev/null | grep -q "[/]usr/bin/gl_fan"; then echo official=1; else echo official=0; fi
        true
        """)
    }

    /// 写风扇配置：定位段名 → 逐项 uci set → commit → 重启插件服务。
    ///
    /// 段名不能写死：插件的 `/etc/config/gl_fanctrl` 里可能是具名的 `config fanctrl 'settings'`，
    /// 也可能是匿名的（`uci show` 显示成 `@fanctrl[0]`）。这里从输出里反查，
    /// 查不到才退回 `@fanctrl[0]`。
    ///
    /// 这段**不能**套 `lowPriority`：里面用了 `$S` 变量和 awk 的单引号，
    /// 被再包一层 `sh -c '…'` 会全部失效。
    func fanWriteCommand(_ assignments: [(String, String)]) -> String {
        var lines: [String] = [
            "S=$(uci -q show gl_fanctrl 2>/dev/null | awk -F. '/[.]enabled=/ {print $2; exit}')",
            "[ -n \"$S\" ] || S=$(uci -q show gl_fanctrl 2>/dev/null | awk -F. 'NR==1{print $2}')",
            "[ -n \"$S\" ] || S='@fanctrl[0]'"
        ]
        for (key, value) in assignments {
            lines.append("uci -q set \"gl_fanctrl.$S.\(key)=\(value)\"")
        }
        lines.append("uci -q commit gl_fanctrl 2>/dev/null && echo committed")
        lines.append("/etc/init.d/gl_fanctrl restart >/dev/null 2>&1 || { /etc/init.d/gl_fanctrl stop >/dev/null 2>&1; /etc/init.d/gl_fanctrl start >/dev/null 2>&1; }")
        lines.append("sleep 1")
        lines.append("true")
        return lines.joined(separator: "; ")
    }

    /// 把任意字符串塞进 shell 的单引号里。值里可能有中文、空格、`$`、甚至换行。
    func shQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 读定时任务全量状态：路由器时钟 + `gl_timer` + `wireless` + 网络冲突 + 硬件探测 + MLO + crontab（v3.6.9）。
    ///
    /// 直接发送单行 POSIX sh 命令（不套 `lowPriority` 的 `sh -c '...'` 二次引号转义），
    /// 定时任务页仅在用户进入时低频读取一次，直发单行命令零引号/换行兼容隐患。
    var scheduleStatusCommand: String {
        [
            "echo @@NOW",
            "date \"+%Y-%m-%d %H:%M|%Z\" 2>/dev/null",
            "echo @@TIMER",
            "uci -q show gl_timer 2>/dev/null",
            "echo @@WIRELESS",
            "uci -q show wireless 2>/dev/null",
            "echo @@NET",
            "echo \"mode=$(uci -q get glconfig.general.mode 2>/dev/null)\"",
            "echo \"lan=$(uci -q get network.lan.ipaddr 2>/dev/null)\"",
            "echo \"guest=$(uci -q get network.guest.ipaddr 2>/dev/null)\"",
            "echo @@HW",
            "if [ -x /etc/init.d/gl_led ] || [ -n \"$(ls /sys/class/leds 2>/dev/null | head -n 1)\" ]; then echo \"led=1\"; else echo \"led=0\"; fi",
            "if [ -n \"$(ubus list gl_screen 2>/dev/null)\" ]; then echo \"screen=1\"; else echo \"screen=0\"; fi",
            "echo @@MLO",
            "[ -f /etc/config/mlo ] && uci -q show mlo 2>/dev/null",
            "echo @@CRON",
            "cat /tmp/gl_crontabs/root 2>/dev/null",
            "true"
        ].joined(separator: "; ")
    }

    /// 原子提交 `gl_timer` 配置并重启服务，最后回读生成的 crontab 条目供校验。
    func buildScheduleCommitCommand(sections: [String: [(String, String)]],
                                    globalSets: [(String, String)],
                                    expectMasterOn: Bool,
                                    verifyCronFile: String?) -> String {
        var lines: [String] = [
            "[ -f /etc/config/gl_timer ] || touch /etc/config/gl_timer"
        ]
        if expectMasterOn || !globalSets.isEmpty {
            lines.append("uci -q get gl_timer.global >/dev/null 2>&1 || uci -q set \"gl_timer.global=global\"")
            if expectMasterOn {
                lines.append("uci -q set \"gl_timer.global.enable=1\"")
            }
            for (key, value) in globalSets {
                lines.append("uci -q set gl_timer.global.\(key)=\(shQuote(value))")
            }
        }
        for (section, items) in sections.sorted(by: { $0.key < $1.key }) {
            lines.append("uci -q get gl_timer.\(section) >/dev/null 2>&1 || uci -q set \"gl_timer.\(section)=timer\"")
            for (key, value) in items {
                lines.append("uci -q set gl_timer.\(section).\(key)=\(shQuote(value))")
            }
        }
        lines.append("uci -q commit gl_timer 2>/dev/null && echo @@COMMITTED")
        lines.append("/etc/init.d/gl_timer restart >/dev/null 2>&1")
        lines.append("sleep 1")
        lines.append("echo @@CRON")
        if let file = verifyCronFile, !file.isEmpty {
            lines.append("cat /tmp/gl_crontabs/crontabs.d/\(file) 2>/dev/null")
        } else {
            lines.append("cat /tmp/gl_crontabs/root 2>/dev/null")
        }
        lines.append("true")
        return lines.joined(separator: "; ")
    }

    /// 读订阅列表。
    ///
    /// 不用 `uci show` 整段解析：多行地址在那种格式里是**跨行**的单引号值，
    /// 一个地址换了行，后面的键值全跟着错位。这里逐段 `uci get`，
    /// 输出成 `键|值` 的行，Swift 侧只按第一个 `|` 切，天然不怕换行。
    var subscriptionsCommand: String {
        lowPriority("""
        echo @@OCSUBS
        for s in $(uci -q show openclash 2>/dev/null | grep '=config_subscribe$' | cut -d= -f1 | cut -d. -f2-); do
          echo "S|$s"
          echo "N|$(uci -q get "openclash.$s.name" 2>/dev/null)"
          echo "E|$(uci -q get "openclash.$s.enabled" 2>/dev/null)"
          echo "U|$(uci -q get "openclash.$s.sub_ua" 2>/dev/null)"
          uci -q get "openclash.$s.address" 2>/dev/null | while IFS= read -r line; do [ -n "$line" ] && echo "A|$line"; done
          # 节点筛选：keyword / ex_keyword 都是 UCI 列表，uci get 一次吐一行。
          uci -q get "openclash.$s.keyword" 2>/dev/null | while IFS= read -r line; do [ -n "$line" ] && echo "K|$line"; done
          uci -q get "openclash.$s.ex_keyword" 2>/dev/null | while IFS= read -r line; do [ -n "$line" ] && echo "X|$line"; done
          uci -q get "openclash.$s.de_ex_keyword" 2>/dev/null | while IFS= read -r line; do [ -n "$line" ] && echo "D|$line"; done
          n=$(uci -q get "openclash.$s.name" 2>/dev/null)
          if [ -n "$n" ]; then
            for ext in yaml yml; do
              f="/etc/openclash/config/$n.$ext"
              if [ -f "$f" ]; then
                # stat -c 在个别固件上没有，退回 date -r；两个都拿不到就不输出，
                # 列表里显示「还没下载」，好歹不会显示一个假时间。
                t=$(stat -c %Y "$f" 2>/dev/null)
                [ -n "$t" ] || t=$(date -r "$f" +%s 2>/dev/null)
                [ -n "$t" ] && echo "T|$t"
                break
              fi
            done
          fi
          echo "."
        done
        true

        """)
    }

    /// 新增（`id == nil`）或覆盖一条订阅。`uci add` 会把新段名打在标准输出上。
    ///
    /// 节点筛选的两个字段是 **UCI 列表**（`list keyword '香港'`），不是普通字符串：
    /// 每次保存先 `delete` 再逐条 `add_list`，否则旧关键词会一直挂在后面，
    /// 改一次多一条，越改越脏。
    func subscriptionSaveCommand(id: String?, name: String, address: String,
                                 ua: String, enabled: Bool,
                                 keywords: [String], excludeKeywords: [String],
                                 defaultExcludeKeywords: [String] = []) -> String {
        var lines: [String] = []
        if let id, !id.isEmpty {
            lines.append("S=\(shQuote(id))")
        } else {
            lines.append("S=$(uci -q add openclash config_subscribe)")
        }
        lines.append("uci -q set \"openclash.$S.name\"=\(shQuote(name))")
        lines.append("uci -q set \"openclash.$S.address\"=\(shQuote(address))")
        lines.append("uci -q set \"openclash.$S.sub_ua\"=\(shQuote(ua))")
        lines.append("uci -q set \"openclash.$S.enabled\"=\(shQuote(enabled ? "1" : "0"))")
        // 新建时把 `sub_convert` 固定成 0（地址本身就是 Clash 配置，不做订阅转换）。
        // 空值会让 openclash.sh 里的 `[ "$sub_convert" -eq 0 ]` 报
        // 「integer expression expected」，那行错误会混进 /tmp/oc_sub.log，
        // 让真正的原因更难认。编辑时不覆盖，交给网页后台。
        if id == nil || id?.isEmpty == true {
            lines.append("uci -q set \"openclash.$S.sub_convert\"='0'")
        }

        lines.append("uci -q delete \"openclash.$S.keyword\" 2>/dev/null; true")
        for k in keywords {
            lines.append("uci -q add_list \"openclash.$S.keyword\"=\(shQuote(k))")
        }
        lines.append("uci -q delete \"openclash.$S.ex_keyword\" 2>/dev/null; true")
        for k in excludeKeywords {
            lines.append("uci -q add_list \"openclash.$S.ex_keyword\"=\(shQuote(k))")
        }
        lines.append("uci -q delete \"openclash.$S.de_ex_keyword\" 2>/dev/null; true")
        if !defaultExcludeKeywords.isEmpty {
            let joined = defaultExcludeKeywords.joined(separator: " ")
            lines.append("uci -q set \"openclash.$S.de_ex_keyword\"=\(shQuote(joined))")
        }
        // 三个筛选列表都空的时候**不碰** keyword_option：网页后台可能特意关掉了筛选，
        // 这里硬写 1 会让它在用户没察觉的情况下开始过滤节点。
        if !keywords.isEmpty || !excludeKeywords.isEmpty || !defaultExcludeKeywords.isEmpty {
            lines.append("uci -q set \"openclash.$S.keyword_option\"='1'")
        }

        lines.append("uci -q commit openclash && echo saved")
        lines.append("true")
        return lowPriority(lines.joined(separator: "; "))
    }

    func subscriptionDeleteCommand(_ sub: ProxySubscription) -> String {
        lowPriority("""
        uci -q delete \(shQuote("openclash.\(sub.id)"))
        uci -q commit openclash && echo deleted
        true

        """)
    }

    func subscriptionEnableCommand(_ sub: ProxySubscription, on: Bool) -> String {
        lowPriority("""
        uci -q set \(shQuote("openclash.\(sub.id).enabled"))=\(shQuote(on ? "1" : "0"))
        uci -q commit openclash && echo saved
        true

        """)
    }

    /// 前台跑一次订阅下载（`openclash.sh <名称> norestart`），把结果原样带回手机。
    ///
    /// 返回四段，各管一件事：
    ///   `@@RC`     —— 脚本的 `exit_code`（OpenClash 就是用它告诉 LuCI 成没成）；
    ///   `@@FILE`   —— `/etc/openclash/config/<名称>.yaml` 的 mtime，文件不在就是空；
    ///   `@@OCLOG`  —— 这一次**新增**的 `/tmp/openclash.log`（脚本正文日志全在这里，
    ///                  `LOG_OUT` 写的是文件不是 stdout，所以光看 stdout 永远是空的）；
    ///   `@@SUBLOG` —— 脚本自己的 stdout/stderr（正常为空，脚本崩了才有）。
    ///
    /// 只取新增的行：先记下当前行数，跑完从 `n+1` 行开始 tail，既有来龙去脉，
    /// 又不会把几百行历史日志整段搬回手机。
    func subscriptionDownloadCommand(_ name: String) -> String {
        let cfg = shQuote("/etc/openclash/config/\(name).yaml")
        return lowPriority("""
        base=$(wc -l < /tmp/openclash.log 2>/dev/null)
        [ -n "$base" ] || base=0
        B=/bin/bash
        [ -x "$B" ] || B=$(command -v bash 2>/dev/null)
        [ -n "$B" ] || B=/bin/sh
        if [ ! -f /usr/share/openclash/openclash.sh ]; then
          echo @@RC
          echo 127
          echo @@FILE
          echo @@OCLOG
          echo "路由器上没有 /usr/share/openclash/openclash.sh（插件没装全？）"
          echo @@SUBLOG
        else
          "$B" /usr/share/openclash/openclash.sh \(shQuote(name)) norestart >/tmp/oc_sub.log 2>&1
          sub_rc=$?
          echo @@RC
          echo "$sub_rc"
          echo @@FILE
          if [ -f \(cfg) ]; then
            t=$(stat -c %Y \(cfg) 2>/dev/null)
            [ -n "$t" ] || t=$(date -r \(cfg) +%s 2>/dev/null)
            echo "$t"
          fi
          echo @@OCLOG
          tail -n +$((base+1)) /tmp/openclash.log 2>/dev/null | tail -n 12
          echo @@SUBLOG
          tail -n 8 /tmp/oc_sub.log 2>/dev/null
        fi
        true

        """)
    }

    /// 删掉路由器上的一个配置文件。
    ///
    /// 和订阅是两回事：订阅段存在 UCI 里，配置文件是 `/etc/openclash/config/` 下的
    /// yaml。删订阅不会删文件（那可能正是内核在跑的那份），所以清理残留得单独来一次。
    ///
    /// 如果删的正好是 `config_path` 指向的那份，就把这个键一起删掉：留着一个指向
    /// 不存在文件的指针，OpenClash 下次启动会直接起不来。
    func configDeleteCommand(_ name: String) -> String {
        let path = "/etc/openclash/config/\(name)"
        return lowPriority("""
        p=\(shQuote(path))
        rm -f "$p" 2>/dev/null
        if [ "$(uci -q get openclash.config.config_path 2>/dev/null)" = "$p" ]; then
          uci -q delete openclash.config.config_path
          uci -q commit openclash
          echo cleared
        fi
        if [ -f "$p" ]; then echo failed; else echo deleted; fi
        true

        """)
    }

    /// 每个数据项对应一段脚本。同一档里的项用换行拼成一条命令，交给同一个 shell 跑完，
    /// 所以“项多了”只是脚本变长，不会多 fork 进程。
    /// 慢档（配置面 / 网口 carrier / 关联台数 / 中继状态 / AP 实测值）隔几拍重算一次。
    ///
    /// 目标是「大约 15 秒刷一遍」：固定 2 秒一拍 → 8 拍。
    /// 写成 `max(1, ...)` 是因为 `n % 0` 在 shell 里是除零错误
    /// （v3.1.7 起间隔不再可调，这个除法其实恒等于 8，留着是防以后又调回可变）。
    private var slowTierMod: Int {
        max(1, Int((15 / max(pollSeconds, 1)).rounded()))
    }

    func script(for item: PollItem) -> String {
        switch item {
        case .core:
            return """
            LC_ALL=C awk 'FNR==1{n=split(FILENAME,p,"/"); print "@@" toupper(p[n])} {print}' /proc/stat /proc/meminfo /proc/net/dev /proc/uptime /proc/loadavg /proc/net/route 2>/dev/null

            """
        case .sensors:
            // 全用 shell 内建（`read`）取数，**一个 fork 都不产生**（v3.1.6）。
            // 原来 `sed -n 1p` 一次、三个 `cat` 每台 cooling_device 各一次，一台机器
            // 2 台 cooling_device + 1 次 sed = 7 次 fork；这颗 MT7987 上 fork 一次约
            // 2~6 ms，2 秒一拍就是 45 ms 的纯开销（实测）。换成 `read -r v < 文件` 后
            // 同一段脚本降到 11 ms。sysfs 里都是一个值一行，`read` 取首行等价于 cat。
            return """
            echo @@TEMP
            read -r p < /proc/gl-hw-info/temperature 2>/dev/null
            if [ -n "$p" ] && [ -r "$p" ]; then read -r v < "$p"; echo "TC $v"; fi
            for f in /sys/class/thermal/thermal_zone*/temp /sys/class/hwmon/hwmon*/temp*_input; do
              if [ -r "$f" ]; then read -r v < "$f"; echo "T $v"; fi
            done
            echo @@FAN
            if [ -r /proc/gl-hw-info/fan_speed ]; then read -r v < /proc/gl-hw-info/fan_speed; echo "F $v"; fi
            for f in /sys/class/hwmon/hwmon*/fan*_input; do
              if [ -r "$f" ]; then read -r v < "$f"; echo "F $v"; fi
            done
            echo @@FANPWM
            for d in /sys/class/thermal/cooling_device*; do
              if [ -r "$d/cur_state" ]; then
                read -r t < "$d/type" 2>/dev/null
                [ -n "$t" ] || t=unknown
                read -r c < "$d/cur_state" 2>/dev/null
                read -r m < "$d/max_state" 2>/dev/null
                echo "$t $c $m"
              fi
            done
            true

            """
        case .flash:
            // GL 固件通过 /proc/gl-hw-info/flash_size 提供真实物理闪存总字节数（如 512 MB = 536870912）；
            // 再配合 /rom 与 / 的 df -k 输出即可完整对齐官方 FlashCard（系统 / 应用 / 可用）口径，
            // 非 GL 固件无该节点时自动回退到 df 估算。
            return """
            echo @@FLASH
            [ -r /proc/gl-hw-info/flash_size ] && echo "HW $(cat /proc/gl-hw-info/flash_size 2>/dev/null)"
            df -k /rom / 2>/dev/null | awk 'NR>1{if($NF=="/rom")print "ROM",$2,$3; else if($NF=="/")print "ROOT",$2,$3,$4}'
            true

            """
        case .devices:
            // 租约只说明「发过 IP」，不能说明「还连着」。三处交叉判断：
            //   NEIGH —— ip neigh 里 REACHABLE/DELAY/PROBE 是内核刚确认过的；
            //   ARP   —— 没装 iproute2 的精简固件退回 /proc/net/arp；
            //   STA   —— WiFi 关联表（station dump），真正连着的客户端才有。
            // 三条命令都很轻，全部失败也只是判不出在线，不会影响列表本身。
            return """
            echo @@LEASES
            cat /tmp/dhcp.leases 2>/dev/null
            echo @@NEIGH
            ip -4 neigh show 2>/dev/null
            echo @@ARP
            cat /proc/net/arp 2>/dev/null
            echo @@STA
            for d in /sys/class/net/*; do
              n=${d##*/}
              [ -e "$d/phy80211" ] || continue
              iw dev "$n" station dump 2>/dev/null | awk '/^Station/{print $2}'
            done
            true

            """
        case .network:
            // 网络页（v2.6.8 按官方 App 的「Internet / 客户端 / 网络端口」三块重做）。
            //
            // **出口不再只认 WAN 口**（v2.6.7 就栽在这）：这台 MT3600BE 的 WAN 口当时
            // 空着，上网走的是 5G 中继 `apclii0`，而脚本只问 `network.interface.wan`，
            // 于是整页「未连接」。现在先取默认路由的 dev（`@@DEFDEV`），
            // 再拿它去比对 wan / wwan 的 `l3_device`，谁在真跑就是谁。
            //
            // **客户端只走 GL 自己的接口**（v2.8.1）：`gl-clients list` 给名单、
            // 名称、IP、接入方式、实时与累计流量、在线状态；`gl-client` 给别名与
            // 设备类型；`gl-black_white_list` 给拦截状态。**不再抓 iwinfo 关联表、
            // 也不再读 `/tmp/dhcp.leases`**——那些是 LuCI 那一套，随机 MAC 一变就与
            // 官方列表对不上（本机实测官方是 9C:…:0D、关联表是 9E:…:8D）。
            // `get_wan_speed` 是全局实时上下行，比 `/proc/net/dev` 差值稳。
            //
            // 中继（v2.9.1）走官方两条通道：配置面 `uci show repeater`——`@main[0]` 是
            // 开关与切换策略，`@network[*]` 是一条条已保存的上级网络（`selected='1'` 的在用）；
            // 状态面 `ubus call repeater status` 给信号、频段、信道、BSSID、来自中继的 DNS。
            // 蜂窝看 `cellular.modem status` 的 `modems`：为空就是没插 Modem。
            //
            // **USB 热点共享是另一条通道（v3.2.1）**：手机开「USB 网络共享」后内核里多
            // 一张网卡（这台 `usb0`），`cellular.modem` 完全不报它——用户 2026-11-18
            // 插着小米 14 开了共享，界面还写「没有检测到 USB Modem」就是这个。
            // `@@USB` 用「`device/../idVendor` 可读」认出挂在 USB 总线上的网卡
            // （`eth0`/`br-lan` 这类平台设备没有 idVendor，天然排除），型号从 sysfs 读。
            // 官方 App 也是手机与 Modem 并列两条（`TetheringService` + `ModemService`），
            // 网页端标签是 `manufacturer + " (Android)"`。**别再合并成一句「USB Modem」**。
            //
            // 无线仍然是 UCI（配置面）+ `iw`（实测面）两路：MTK 私有驱动下
            // 读不到 SSID 的 VAP 很常见（主 SSID 被 `disabled=1` 关掉时就是这样），
            // 所以 SSID / 加密 / 开关一律以 UCI 为准，`iw` 只补信道、频宽、功率。
            //
            // **`iwinfo` 全部换成 `iw`（v3.1.6，这条是本页最值钱的一次优化）**：
            // 实机测同一件事 —— `iwinfo rai0 info` 单次 **183~191 ms**，`iw dev rai0 info`
            // 只要 **11~12 ms**，差 16 倍（`iwinfo` 会去问驱动的 VAP/HW mode 一大堆东西，
            // `iw` 只读一份 nl80211 快照）。原来这一页每拍跑 3 个 AP + 1 个上游 =
            // 4 次 `iwinfo` ≈ **560 ms**，纯属白烧。`iw` 的输出顺序和字段不同，所以在
            // shell 里用 awk 把它**改写成老格式**（`Channel:` / `HT Mode: HT80` /
            // `Tx-Power:` / `ESSID:` / `Signal:` / `Bit Rate:`），Swift 侧一个字没改。
            // 拿不到的行就不输出，`band.width` / `band.channel` 会自然退回 UCI 的配置值。
            //
            // **配置面按「慢档」缓存（v3.1.6）**：`uci show *`、端口 carrier、关联台数、
            // 中继状态、AP 实测值这些**用户不动就不会变**的东西，每拍都重算一次能占到
            // 整条脚本的四成。现在它们整段跑完写进 `/tmp/.opwrt-mon-cfg`，之后
            // `slowTierMod` 拍里只 `cat` 回放（约 2 ms），到点（约 15 秒）才重算一次。
            // 回放出来的是**同样的 `@@` 分段文本**，所以解析侧完全无感。
            // 写完配置（改信道 / 改 SSID / 改名…）时 App 会先删掉这份快照（见
            // `bootstrapRefresh`），下一拍立刻重算，不会看到 15 秒前的旧值。
            //
            // **物理网口的 carrier / 速率走 ubus，不读 sysfs**（v2.9.2）：这台机器
            // （MTK `15100000.ethernet`）的 `cat /sys/class/net/eth0/carrier` 直接报
            // "Invalid argument"，以前被兜成 0，WAN 口插没插线永远读不出。
            // `ubus call network.device status` 是 netifd 自己的数据，给 `carrier`
            // （true/false）与 `speed`（"1000F" = 1000 兆全双工、"0H" = 断开）。
            // ⚠️ 那段 JSON 必须用单引号拼变量（`'{"name":"'"$n2"'"}'`）：写成
            // `"{\"name\":\"$n2\"}"` 的话 Swift 的 `\"` 先被吃成 `"`，shell 拿到的是
            // `"{"name":"$n2"}"`，引号在第二个 `"` 处就闭合了，拼出来少引号、ubus 直接报错。
            // （v3.1.6 起这一段的循环变量叫 `n2`：`n` 已经给慢档的拍数计数器用了。）
            //
            // **`usb*` 不进网口列表（v3.2.1）**：手机 USB 热点共享会让内核多出一张
            // `usb0`，它有 `device` 却没有载波也没有地址，混进「网络端口」只是多一个
            // 永远「未插线」的假口。它归蜂窝那张卡（见上面的 `@@USB`）。
            //
            // **上级无线按「哪条真连上了」挑接口，不是按「哪条存在」（v3.1.10）**：
            // 这台机器挂了两条中继虚接口——`apclii0` 是 5G，`apcli0` 是 2.4G。
            // 原来写的是 `for i in apclii0 apcli0` + 见到目录就 `break`，只要
            // `/sys/class/net/apclii0` 存在就停在它上面。用户把上级换成 2.4G 的
            // `@Ruijie-s0051` 之后，`apclii0` 还在（未连接、没有 ssid、station dump 空），
            // 于是整段什么都没输出 → 界面「信号 —」「协商速率 —」（2026-11-17 20:02）。
            // 现在先 `iw dev "$i" link`，输出里有 `Not connected` 或为空就跳过；
            // 真正连上的那条才取 SSID / 信号 / 速率 / 信道 / 频宽，取完 `break`。
            // `link` 的输出和 `station dump` 字段名一致（`SSID:` / `signal:` / `tx bitrate:`），
            // 少两趟 awk，也更直接。
            //
            // ⚠️⚠️ **这段脚本的注释绝不写进 shell**（v2.9.3 的血债）：SSH 的 exec 命令串
            // 是**整条**送过去的，dropbear 的 `MAX_STRING_LEN` 正好 9000 字节，超了不发数据、
            // 直接 `Exit: String too long` 断连。v2.9.2 把上面这段说明写成 shell 注释（中文
            // 一个字 3 字节），光注释就 1126 B，概览页 core+sensors+flash+network 拼到 9389 B
            // ——整个界面一条数据都没有。要写说明就写在这儿（Swift 注释不上线）。
            return """
            D=$(ip route 2>/dev/null | awk '/^default/{print $5; exit}')
            echo @@DEFDEV
            echo "$D"
            echo @@WANST
            ubus call network.interface.wan status 2>/dev/null
            echo @@WWANST
            ubus call network.interface.wwan status 2>/dev/null
            echo @@TETHST
            ubus call network.interface.tethering status 2>/dev/null
            echo @@LANST
            ubus call network.interface.lan status 2>/dev/null
            echo @@WANSPD
            ubus call gl-clients get_wan_speed 2>/dev/null
            echo @@TRAFFIC
            cat "/sys/class/net/$D/statistics/rx_bytes" "/sys/class/net/$D/statistics/tx_bytes" 2>/dev/null
            echo @@CONN
            wc -l < /proc/net/nf_conntrack 2>/dev/null
            echo @@CLIENTS
            if command -v jsonfilter >/dev/null 2>&1; then
              ubus call gl-clients list 2>/dev/null | jsonfilter -e '@.clients.*' 2>/dev/null \
                | sed -e 's/"last_rx": *\\[[^]]*\\]/"last_rx":[]/g' -e 's/"last_tx": *\\[[^]]*\\]/"last_tx":[]/g' -e 's/"ipv6": *\\[[^]]*\\]/"ipv6":[]/g'
            fi
            echo @@GCONF
            uci show gl-client 2>/dev/null | grep -E '\\.(mac|alias|class)='
            echo @@LEASES
            cat /tmp/dhcp.leases 2>/dev/null
            echo @@LEASEN
            wc -l < /tmp/dhcp.leases 2>/dev/null
            echo @@UPWIFI
            for i in apclii0 apcli0 apcli1 apclii1 apcli2 apclii2; do
              [ -d "/sys/class/net/$i" ] || continue
              L=$(iw dev "$i" link 2>/dev/null)
              case "$L" in *"Not connected"*|'') continue;; esac
              echo "$L" | awk '/^[[:space:]]*SSID:/{sub(/^[[:space:]]*SSID:[[:space:]]*/,""); print "ESSID: " $0} /^[[:space:]]*signal:/{print "Signal: " $2 " dBm"} /^[[:space:]]*tx bitrate:/{print "Bit Rate: " $3 " " $4}'
              iw dev "$i" info 2>/dev/null | awk '/^[[:space:]]*channel /{ch=""; w=""; for(k=1;k<=NF;k++){if($k=="channel")ch=$(k+1); if($k=="width:")w=$(k+1)} if(ch!="")print "Channel: " ch; if(w!="")print "HT Mode: HT" w}'
              break
            done
            C=/tmp/.opwrt-mon-cfg
            N=/tmp/.opwrt-mon-n
            n=$(cat $N 2>/dev/null)
            [ -n "$n" ] || n=0
            n=$((n+1))
            [ $n -gt 100000 ] && n=1
            echo $n > $N 2>/dev/null
            if [ -s $C ] && [ $((n % \(slowTierMod))) -ne 0 ]; then
              cat $C 2>/dev/null
            else
              {
                echo @@NETCFG
                uci show network 2>/dev/null
                echo @@DHCPCFG
                uci show dhcp 2>/dev/null
                WC=$(uci show wireless 2>/dev/null)
                echo @@WLCFG
                echo "$WC" | grep -E '\\.(band|channel|htmode|s1g_chanbw|txpower|disabled|ssid|ifname|iface|mldgroup|network|mode|device|encryption|guest|iot|multi_ap|key|hidden|random_bssid|dfs_enable|hwmode|percentag_enable|init|mld)='
                echo @@WLSTA
                for i in $(echo "$WC" | sed -n "s/^wireless\\.[^.=]*\\.ifname='\\(.*\\)'/\\1/p"); do
                  [ -d "/sys/class/net/$i" ] || continue
                  echo "$i $(iw dev "$i" station dump 2>/dev/null | grep -c '^Station')"
                done
                echo @@BLACK
                uci show gl-black_white_list 2>/dev/null | grep -E '\\.(mac|mode|enable)='
            echo @@REPEATER
            uci show repeater 2>/dev/null
            echo @@REPSTAT
            ubus call repeater status 2>/dev/null
            echo @@MODEM
            ubus call cellular.modem status 2>/dev/null
            echo @@USB
            for d in /sys/class/net/*; do
              n3=${d##*/}
              [ -r "$d/device/../idVendor" ] || continue
              read -r mf < "$d/device/../manufacturer" 2>/dev/null
              read -r pd < "$d/device/../product" 2>/dev/null
              ip4=$(ip -4 addr show dev "$n3" 2>/dev/null | awk '/inet /{print $2; exit}')
              ip4=${ip4%%/*}
              [ -n "$ip4" ] && up=1 || up=0
              [ -n "$mf" ] || mf=-
              [ -n "$pd" ] || pd=-
              echo "USB|$n3|$up|${ip4:--}|$mf|$pd"
            done
            for d in /sys/class/net/*; do
              n2=${d##*/}
              case "$n2" in lo|br-*|*.*|ppp*|apcli*|ra*|rai*|rax*|wlan*|usb*|sit*|gre*|tun*|tap*|bond*|veth*|docker*|ifb*) continue;; esac
              [ -e "$d/device" ] || continue
              st=$(ubus call network.device status '{"name":"'"$n2"'"}' 2>/dev/null)
              c=$(printf '%s' "$st" | jsonfilter -e '@.carrier' 2>/dev/null)
              if [ -n "$c" ]; then
                case "$c" in true) c=1;; *) c=0;; esac
                s=$(printf '%s' "$st" | jsonfilter -e '@.speed' 2>/dev/null)
                case "$s" in *F) x=full;; *H) x=half;; *) x=;; esac
                s=${s%[FH]}
                case "$s" in ''|*[!0-9]*) s=0;; esac
                if [ "$c" != 1 ]; then s=0; x=; fi
              else
                c=$(cat "$d/carrier" 2>/dev/null); [ -n "$c" ] || c=0
                s=$(cat "$d/speed" 2>/dev/null); [ "$s" = "-1" ] && s=0; [ -n "$s" ] || s=0
                x=$(cat "$d/duplex" 2>/dev/null)
              fi
              echo "@@PORT $n2"
              echo "$c $s $x"
            done
            for a in ra0 rai0 rax0; do
              [ -d "/sys/class/net/$a" ] || continue
              echo "@@AP $a"
              iw dev "$a" info 2>/dev/null | awk '/^[[:space:]]*channel /{ch=""; w=""; for(k=1;k<=NF;k++){if($k=="channel")ch=$(k+1); if($k=="width:")w=$(k+1)} if(ch!="")print "Channel: " ch; if(w!="")print "HT Mode: HT" w} /^[[:space:]]*txpower /{print "Tx-Power: " int($2)}'
            done
              } > $C.tmp 2>/dev/null
              [ -s $C.tmp ] && mv $C.tmp $C
              cat $C 2>/dev/null
            fi
            true

            """
        case .clashState:
            return """
            echo @@OCSTATE
            set -- $(pidof clash clash_meta clash_tun clash_lite mihomo 2>/dev/null); OCPID=$1
            if [ -n "$OCPID" ]; then echo running
            elif [ -d /usr/share/openclash ] || [ -x /etc/init.d/openclash ]; then echo stopped
            else echo missing; fi
            echo @@OCPID; echo "$OCPID"
            echo @@OCMODE; uci -q get openclash.config.proxy_mode 2>/dev/null
            echo @@OCCONFIG; uci -q get openclash.config.config_path 2>/dev/null
            echo @@OCCONFIGS; ls /etc/openclash/config/*.yaml /etc/openclash/config/*.yml 2>/dev/null | xargs -n1 basename 2>/dev/null
            echo @@OCPORT; p=$(uci -q get openclash.config.cn_port 2>/dev/null); [ -n "$p" ] || p=9090; echo "$p"
            echo @@OCSECRET; uci -q get openclash.config.dashboard_password 2>/dev/null
            echo @@OCDASH; uci -q get openclash.config.default_dashboard 2>/dev/null
            echo @@OCDIRS; for d in zashboard metacubexd yacd dashboard; do [ -d "/usr/share/openclash/ui/$d" ] && echo "$d"; done
            true

            """
        case .clashTraffic, .clashConnections:
            return metricsScript
        }
    }

    /// OpenClash 指标：一条命令里把状态、流量、连接表、内核内存/CPU、负载全取回来。
    ///
    /// 端口和密钥在这里自己查，不再依赖“状态档先跑过”。旧版靠状态查询把端口写进
    /// openClash.panelPort，一旦那条命令失败、或者切页时顺序不对，/traffic 就打在
    /// 默认 9090 上、或者带着错的密钥返回 4xx，界面就永远停在 0。
    /// 取数做了三层兜底：带密钥 curl → 不带密钥 curl → wget（部分固件只有 wget）。
    ///
    /// /traffic 必须只留**一行**：它是流式的，每秒吐一个 JSON 对象且不断开连接，
    /// 不截断的话一次会抓到好几行拼在一起（`{"up":1}{"up":2}`），解析必然失败。
    /// 用 `head -n 1` 拿到第一行就关管道，顺带把耗时从 3 秒压到 1 秒左右。
    ///
    /// ⚠️ 这里**返回裸脚本、不套 `lowPriority`**（v2.9.3）：它只被 `script(for:)` 用，
    /// 外层 `command(for:)` 会统一包一次 `nice -n 19 sh -c '…'`。以前在这层又包了一次，
    /// 等于把单引号转义做了两遍（`'` → `'\''` 再翻一次），代理页那条命令被撑到 9237 B，
    /// 越过 dropbear 的 9000 字节上限——这一页也是一条数据都回不来的。
    var metricsScript: String {
        """
        CURL=$(command -v curl 2>/dev/null)
        WGET=$(command -v wget 2>/dev/null)
        PORT=$(uci -q get openclash.config.cn_port 2>/dev/null)
        [ -n "$PORT" ] || PORT=9090
        SECRET=$(uci -q get openclash.config.dashboard_password 2>/dev/null)
        set -- $(pidof clash clash_meta clash_tun clash_lite mihomo 2>/dev/null); OCPID=$1
        echo @@OCSTATE
        if [ -n "$OCPID" ]; then echo running
        elif [ -d /usr/share/openclash ] || [ -x /etc/init.d/openclash ]; then echo stopped
        else echo missing; fi
        echo @@OCPID; echo "$OCPID"
        echo @@OCPORT; echo "$PORT"
        echo @@OCSECRET; echo "$SECRET"
        echo @@TRAFFIC
        T=""
        if [ -n "$OCPID" ] && [ -n "$CURL" ]; then
          if [ -n "$SECRET" ]; then T=$($CURL -s -N -f -m 2 -H "Authorization: Bearer $SECRET" "http://127.0.0.1:$PORT/traffic" 2>/dev/null | head -n 1); fi
          [ -n "$T" ] || T=$($CURL -s -N -f -m 2 "http://127.0.0.1:$PORT/traffic" 2>/dev/null | head -n 1)
        fi
        if [ -z "$T" ] && [ -n "$OCPID" ] && [ -n "$WGET" ]; then
          T=$($WGET -q -O - -T 2 "http://127.0.0.1:$PORT/traffic" 2>/dev/null | head -n 1)
        fi
        echo "$T"
        echo @@CONN
        C=""
        if [ -n "$OCPID" ] && [ -n "$CURL" ]; then
          if [ -n "$SECRET" ]; then C=$($CURL -s -f -m 3 -H "Authorization: Bearer $SECRET" "http://127.0.0.1:$PORT/connections" 2>/dev/null); fi
          [ -n "$C" ] || C=$($CURL -s -f -m 3 "http://127.0.0.1:$PORT/connections" 2>/dev/null)
        fi
        if [ -z "$C" ] && [ -n "$OCPID" ] && [ -n "$WGET" ]; then
          C=$($WGET -q -O - -T 3 "http://127.0.0.1:$PORT/connections" 2>/dev/null)
        fi
        echo "$C"
        echo @@OCSTATUS
        if [ -n "$OCPID" ]; then awk '/^VmRSS|^Threads/' /proc/$OCPID/status 2>/dev/null; fi
        echo @@OCSTAT
        if [ -n "$OCPID" ]; then cat /proc/$OCPID/stat 2>/dev/null; fi
        echo @@SYSTAT
        read -r SY < /proc/stat 2>/dev/null; echo "$SY"
        echo @@LOADAVG
        read -r LD < /proc/loadavg 2>/dev/null; echo "$LD"
        true

        """
    }
    /// 把同一页的项拼成一条命令：同一个 shell 里按顺序跑完，只有一次进程创建。
    /// 有几项共用一个脚本（比如流量和连接数合成的一条），这里按内容去重，避免重复执行。
    func command(for items: [PollItem]) -> String {
        var seen = Set<String>()
        var parts: [String] = []
        for item in items {
            let body = script(for: item)
            if seen.insert(body).inserted { parts.append(body) }
        }
        return lowPriority(parts.joined(separator: "\n"))
    }

    /// SSH exec 命令串的硬上限：dropbear 的 `MAX_STRING_LEN` = **9000 字节**（实测
    /// 9000 能过、9100 直接 EOF）。超了服务器一条输出都不回，客户端只能看到
    /// `Exit (root): String too long`，界面表现就是「什么数据都不显示」——v2.9.2
    /// 概览页拼到 9389 B 正是这个下场。这里留 1000 B 余量。
    ///
    /// 实际占用（v3.1.12 修掉外壳重复后，`tmp/selftest.cmd` 每次出包前现算）：
    /// 概览 5225 / 网络 4114 / 代理 2913，最宽的一条离 9000 还有 3775。
    static let commandBudget = 8000

    /// 按项切成若干条命令，保证每条都不超过 [`commandBudget`]。
    ///
    /// 原来一条命令装一整页的项，脚本一长就整页没数据、还看不出原因。切块后最多多花
    /// 一次 exec（几十毫秒），换来的是「脚本再长也只会慢一点，不会全空」。
    /// 修掉 `lowPriority` 里正文写两遍之后，概览页 4 项拼起来是 ~5.2 KB、**一条就够**；
    /// 以前是 2295 + 8175 两条，白多一次 exec。
    func commands(for items: [PollItem]) -> [String] {
        var result: [String] = []
        var batch: [PollItem] = []
        for item in items {
            let candidate = batch + [item]
            if !batch.isEmpty, command(for: candidate).utf8.count > Self.commandBudget {
                result.append(command(for: batch))
                batch = [item]
            } else {
                batch = candidate
            }
        }
        if !batch.isEmpty { result.append(command(for: batch)) }
        return result
    }

    /// 访问检测脚本。
    ///
    /// 四个站点**并行**探（各 `&` 后台跑，最后 `wait`），所以整条命令最多花一个
    /// `-m 4` 的时间，而不是四个串起来 20 秒——SSH 通道是串行的，串行检测会把
    /// 正在跑的轮询一起堵住。毫秒换算也挪回 Swift 侧，不再为每条结果 fork 一次 awk。
    var accessCommand: String {
        lowPriority("""
        echo @@CHECK
        p(){ r=$(curl -s -o /dev/null -L -m 4 -w '%{http_code} %{time_total}' "https://$2" 2>/dev/null); printf 'C %s %s\\n' "$1" "$r"; }
        p baidu www.baidu.com &
        p netease music.163.com &
        p github github.com &
        p youtube www.youtube.com &
        wait
        """)
    }
}

func formatBytes(_ value: Double) -> String {
    let parts = splitBytes(value)
    return "\(parts.number) \(parts.unit)"
}

/// 把字节数拆成「数值」「单位」两段，给列表右列的分列对齐用。
///
/// 设备行右侧那两列（实时速率、累计流量）必须**数字右对齐、单位单独一列**。
/// 整串右对齐时，`378 B/s` 和 `42.9 KB/s` 宽度差好几个字符，箭头和单位
/// 一列一列都错开，看着就是歪的（用户 2026-11-16：「网速长短不一样看着很乱」）。
func splitBytes(_ value: Double) -> (number: String, unit: String) {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var number = max(0, value)
    var index = 0
    while number >= 1024 && index < units.count - 1 {
        number /= 1024
        index += 1
    }
    return (String(format: index == 0 ? "%.0f" : "%.1f", number), units[index])
}

/// 闪存容量格式：不到 1 MB 取整显示 KB；MB/GB 整数值（如 512.0 MB、1.0 GB）自动省略 `.0`。
func formatFlashBytes(_ value: UInt64) -> String {
    let bytes = Double(value)
    if bytes < 1024 * 1024 {
        return String(format: "%.0f KB", bytes / 1024)
    }
    let units = ["MB", "GB", "TB"]
    var number = bytes / (1024 * 1024)
    var index = 0
    while number >= 1024 && index < units.count - 1 {
        number /= 1024
        index += 1
    }
    let rounded = number.rounded()
    if abs(number - rounded) < 0.05 {
        return String(format: "%.0f %@", rounded, units[index])
    }
    return String(format: "%.1f %@", number, units[index])
}

func formatSpeed(_ value: Double) -> String {
    formatBytes(value) + "/s"
}

func formatUptime(_ seconds: Double) -> String {
    let total = Int(seconds)
    let days = total / 86400
    let hours = (total % 86400) / 3600
    let minutes = (total % 3600) / 60
    if days > 0 { return "\(days)天 \(hours)小时" }
    if hours > 0 { return "\(hours)小时 \(minutes)分钟" }
    return "\(minutes)分钟"
}

/// 把采集脚本输出的一行按空格切开。
///
/// 这条 `line.split(separator: " ").map(String.init)` 原本在五个解析函数里各写一遍
/// （访问检查、闪存、DHCP 租约、邻居表、ARP 表），除了重复之外没有任何差别。
///
/// 参数写成具体的 `Substring` 而不是 `S: StringProtocol`：泛型版本在 CI 上编译不过。
/// 原因是 `" "` 这个字面量同时能推断成 `Character`（`Collection.split(separator:)`）
/// 和 `String`（Swift 5.7 起 `String` 也算 `RegexComponent`，走
/// `StringProtocol.split(separator: some RegexComponent)`），接收方是泛型时
/// 两个重载的优先级分不出高低，报 `ambiguous use of 'split'`。
/// 五个调用点传的都是 `text.split(separator: "\n")` 出来的 `Substring`，
/// 所以收窄成具体类型就回到原来那五行代码的写法，顺带把 `" "` 标成 `Character`
/// 让重载只剩一个候选。
private func splitFields(_ line: Substring) -> [String] {
    line.split(separator: " " as Character).map(String.init)
}


/// 落盘用的流量快照：`SubscriptionUsage` 负责算，这里只负责存。
///
/// 多一个 `savedAt`：判断这份缓存是不是太旧了——太久以前的数字画出来只会误导。
/// 存成独立类型而不是给 `SubscriptionUsage` 加 `Codable`：后者将来改字段
/// （比如机场新增一个 `reset_day`）会顺带改掉磁盘格式，旧数据就解不出来了。
private struct StoredUsage: Codable {
    var upload: Int64
    var download: Int64
    var total: Int64
    var expire: TimeInterval?
    var savedAt: TimeInterval

    init(_ usage: SubscriptionUsage) {
        upload = usage.upload
        download = usage.download
        total = usage.total
        expire = usage.expire
        savedAt = Date().timeIntervalSince1970
    }

    var usage: SubscriptionUsage {
        SubscriptionUsage(upload: upload, download: download, total: total, expire: expire)
    }
}
