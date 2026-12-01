import SwiftUI

/// 定时任务页（固件 `gl_timer`）。
///
/// 和风扇页同一个思路：**App 只当遥控器**。真正的执行者是路由器上的 crond，
/// 由 `/etc/init.d/gl_timer` 把 uci 配置翻成 `/tmp/gl_crontabs/crontabs.d/*`。
/// 所以手机锁屏、App 被杀、SSH 断开都不影响定时；反过来说，任何「到点做事」
/// 的逻辑都不许写进 App——SSH 一断就全停。
///
/// 官方页面（`www/views/gl-sdk4-ui-timedtask.common.js.gz`）有四块：定时重启、
/// Wi-Fi 定时开关（按频段、主 / 访客）、Wi-Fi 定时切发射功率、LED / 屏幕定时。
/// 这里做其中三块：**定时重启、Wi-Fi 定时开关、LED 定时**。
/// 切功率那条要重启 Wi-Fi 才换档、多数人用不上；屏幕这台机器没有（`ledAvailable`
/// 就是靠 `/sys/class/leds` 探出来的，屏幕同理没探到就不显示）。
struct ScheduleView: View {
    @Environment(AppModel.self) private var model: AppModel

    /// 刚按下、还没回读落地的开关值，键是任务 id（`reboot` / `led` / 频段段名）。
    ///
    /// 写入要 `uci set` + commit + 重启服务再回读，前后 1~2 秒；这段时间里 body 会重绘，
    /// 开关的 `get` 还拿着旧值，画面就是「点一下、弹回去、过一秒又跳过来」。
    /// 和风扇页那个 `pendingEnabled` 同一个道理，这里因为有好几条任务，用字典存。
    @State private var pending: [String: Bool] = [:]

    var body: some View {
        Form {
            if !model.schedule.loaded {
                loadingSection
            } else {
                if !model.schedule.cronEnabled && model.schedule.activeCount > 0 {
                    cronOffSection
                }
                rebootSection
                wifiSection
                if model.schedule.ledAvailable {
                    ledSection
                }
                footnoteSection
            }
        }
        .themedFormBackground()
        // 推上来的页面拿不到根页的环境值：按钮文字走主色，开关各自 `.blueSwitch()`。
        .primaryButtons()
        .navigationTitle("定时任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task { await model.refreshSchedule() }
    }

    // MARK: - 骨架

    /// 还没读到配置时画占位。不能照默认值渲染——那会先闪一屏「全都没启用」。
    private var loadingSection: some View {
        Section {
            ForEach(0..<3, id: \.self) { _ in
                HStack {
                    SkeletonBar(width: 96, height: 13)
                    Spacer()
                    SkeletonBar(width: 44, height: 13)
                }
                .padding(.vertical, 4)
                .adaptiveRowBackground()
            }
        }
    }

    // MARK: - 定时重启

    private var rebootSection: some View {
        Section {
            Toggle("每周定时重启", isOn: rebootBinding)
            .blueSwitch()
            .adaptiveRowBackground()

            NavigationLink {
                RebootTimeView(minutes: model.schedule.rebootMinutes,
                               week: model.schedule.rebootWeek)
            } label: {
                HStack {
                    Text("重启时间")
                    Spacer(minLength: 8)
                    Text(model.schedule.rebootSummary)
                        .foregroundStyle(.secondary)
                }
            }
            .adaptiveRowBackground()
        } header: {
            Text("定时重启")
        } footer: {
            Text("到点直接重启，正在进行的下载 / 上传会被中断；路由器断电期间错过的那一次不会补跑。")
        }
    }

    // MARK: - Wi-Fi 定时

    private var wifiSection: some View {
        Section {
            if model.schedule.wifi.isEmpty {
                Text(emptyWifiText)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .adaptiveRowBackground()
            } else {
                ForEach(model.schedule.wifi) { timer in
                    Toggle(timer.title, isOn: wifiBinding(timer))
                    .blueSwitch()
                    .adaptiveRowBackground()

                    NavigationLink {
                        WindowTimeView(timer: timer, window: currentWindow(timer))
                    } label: {
                        HStack {
                            Text("时间")
                            Spacer(minLength: 8)
                            Text(currentWindow(timer).summary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                    .adaptiveRowBackground()
                }
            }
        } header: {
            Text("Wi-Fi 定时")
        } footer: {
            Text("到「开」的时刻把该频段的 SSID 打开，到「关」的时刻关掉。关掉时正连着这个频段的设备（包括这台手机）会掉线。")
        }
    }

    /// 带临时值的开关绑定：按下去先显示新状态，写完（或失败）再交回真实值。
    private var rebootBinding: Binding<Bool> {
        Binding(
            get: { pending["reboot"] ?? model.schedule.rebootEnabled },
            set: { value in
                pending["reboot"] = value
                Task { @MainActor in
                    await model.setRebootSchedule(enabled: value,
                                                  minutes: model.schedule.rebootMinutes,
                                                  week: model.schedule.rebootWeek)
                    pending["reboot"] = nil
                }
            }
        )
    }

    private func wifiBinding(_ timer: WifiTimer) -> Binding<Bool> {
        Binding(
            get: { pending[timer.section] ?? currentWindow(timer).enabled },
            set: { value in
                pending[timer.section] = value
                Task { @MainActor in
                    var window = currentWindow(timer)
                    window.enabled = value
                    await model.setWifiSchedule(timer, window: window)
                    pending[timer.section] = nil
                }
            }
        )
    }

    private var ledBinding: Binding<Bool> {
        Binding(
            get: { pending["led"] ?? model.schedule.led.enabled },
            set: { value in
                pending["led"] = value
                Task { @MainActor in
                    var window = model.schedule.led
                    window.enabled = value
                    await model.setLedSchedule(window)
                    pending["led"] = nil
                }
            }
        )
    }

    /// 频段行按 `model.schedule.wifi` 里的当前值取；这里再查一遍是因为
    /// 开关的 `set` 会把整份 window 写回去，行内的 `get` 必须拿到最新的那份。
    private func currentWindow(_ timer: WifiTimer) -> TimerWindow {
        model.schedule.wifi.first { $0.id == timer.id }?.window ?? timer.window
    }

    private var emptyWifiText: String {
        if !model.schedule.powerSwitchBands.isEmpty {
            let bands = model.schedule.powerSwitchBands
                .map { $0 == "2G" ? "2.4 GHz" : $0 }
                .joined(separator: "、")
            return "\(bands) 在固件里被设成「定时切换发射功率」，本页改不了；要改回「定时开关」请用网页后台。"
        }
        return "这台路由器上没有可以定时的 Wi-Fi。"
    }

    // MARK: - LED 定时

    private var ledSection: some View {
        Section {
            Toggle("指示灯定时", isOn: ledBinding)
            .blueSwitch()
            .adaptiveRowBackground()

            NavigationLink {
                WindowTimeView(timer: nil, window: model.schedule.led)
            } label: {
                HStack {
                    Text("时间")
                    Spacer(minLength: 8)
                    Text(model.schedule.led.summary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .adaptiveRowBackground()
        } header: {
            Text("指示灯")
        } footer: {
            Text("到「关」的时刻熄灭路由器面板上的指示灯，晚上不再晃眼；Wi-Fi 和网络照常工作。")
        }
    }

    // MARK: - 说明

    private var cronOffSection: some View {
        Section {
            Label {
                Text("固件里的定时总开关是关的（gl_timer.global.enable=0），下面这些任务不会执行。把任意一条重新打开一次，就会顺手把总开关打开。")
                    .font(.system(size: 12))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(.orange)
            .adaptiveRowBackground()
        }
    }

    private var footnoteSection: some View {
        Section {
        } footer: {
            Text("定时由路由器自己的 crond 执行，时间按路由器的本地时区算；App 退出、手机锁屏都不影响。路由器整机断电期间错过的那一次不会补跑。")
        }
    }
}

// MARK: - 编辑页

/// 定时重启的时间与星期。
///
/// **不改启用状态**：这里只改「几点、周几」，开关留在列表页上。
/// 从编辑页顺手把任务打开，用户会以为自己只是改了个时间。
struct RebootTimeView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var minutes: Int
    @State private var week: Set<Int>
    @State private var saving = false
    @State private var errorText: String?

    init(minutes: Int, week: Set<Int>) {
        _minutes = State(initialValue: minutes)
        _week = State(initialValue: week)
    }

    var body: some View {
        Form {
            Section("重启时间") {
                TimeWheel(minutes: $minutes)
                    .listRowInsets(EdgeInsets())
                    .adaptiveRowBackground()
            }
            Section("重复") {
                WeekdayPicker(week: $week)
                    .padding(.vertical, 2)
                    .adaptiveRowBackground()
            }
            if let errorText {
                Section {
                    Text(errorText)
                        .font(.system(size: 13))
                        .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
                        .adaptiveRowBackground()
                }
            }
        }
        .themedFormBackground()
        .primaryButtons()
        .navigationTitle("定时重启")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if saving {
                    ProgressView().controlSize(.small)
                } else {
                    Button("保存") { Task { await save() } }
                        .fontWeight(.semibold)
                        .navBarTint()
                }
            }
        }
    }

    private func save() async {
        saving = true
        errorText = nil
        let ok = await model.setRebootSchedule(enabled: model.schedule.rebootEnabled,
                                               minutes: minutes, week: week)
        saving = false
        if ok { dismiss() } else { errorText = "没写进去，请确认连接还在，再试一次。" }
    }
}

/// 一组「开 / 关」时间段（Wi-Fi / LED 共用）。
struct WindowTimeView: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let timer: WifiTimer?
    @State private var window: TimerWindow
    @State private var saving = false
    @State private var errorText: String?

    init(timer: WifiTimer?, window: TimerWindow) {
        self.timer = timer
        _window = State(initialValue: window)
    }

    var body: some View {
        Form {
            Section("开启时刻") {
                TimeWheel(minutes: $window.onMinutes)
                    .listRowInsets(EdgeInsets())
                    .adaptiveRowBackground()
            }
            Section("关闭时刻") {
                TimeWheel(minutes: $window.offMinutes)
                    .listRowInsets(EdgeInsets())
                    .adaptiveRowBackground()
            }
            Section("重复") {
                WeekdayPicker(week: $window.week)
                    .padding(.vertical, 2)
                    .adaptiveRowBackground()
            }
            Section {
            } footer: {
                Text(timer == nil
                     ? "关掉后路由器面板全黑，Wi-Fi 与网络照常工作。"
                     : "「关」到点时这个频段的 SSID 会消失，正连着的设备（包括这台手机）会掉线。")
            }
            if let errorText {
                Section {
                    Text(errorText)
                        .font(.system(size: 13))
                        .foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.22))
                        .adaptiveRowBackground()
                }
            }
        }
        .themedFormBackground()
        .primaryButtons()
        .navigationTitle(timer?.title ?? "指示灯定时")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if saving {
                    ProgressView().controlSize(.small)
                } else {
                    Button("保存") { Task { await save() } }
                        .fontWeight(.semibold)
                        .navBarTint()
                }
            }
        }
    }

    private func save() async {
        saving = true
        errorText = nil
        // 开 / 关是同一个时刻等于「永远不开」：固件两条 crontab 会打架，
        // 官方页面在这种情况下直接拒绝保存，这里也一样。
        guard window.onMinutes != window.offMinutes else {
            saving = false
            errorText = "开启和关闭不能是同一时刻。"
            return
        }
        let ok: Bool
        if let timer {
            ok = await model.setWifiSchedule(timer, window: window)
        } else {
            ok = await model.setLedSchedule(window)
        }
        saving = false
        if ok { dismiss() } else { errorText = "没写进去，请确认连接还在，再试一次。" }
    }
}

// MARK: - 控件

/// 24 小时制的时间轮盘（小时 + 分钟）。
///
/// 不用系统 `DatePicker`：它跟着手机的 12/24 小时设置变，而路由器上的 cron 只认 24 小时。
/// 两边显示不一致时，用户看到的「晚上 10 点」和真正执行的那一刻就对不上。
struct TimeWheel: View {
    @Binding var minutes: Int

    private var hour: Binding<Int> {
        Binding(get: { min(max(minutes / 60, 0), 23) },
                set: { minutes = $0 * 60 + minutes % 60 })
    }

    private var minute: Binding<Int> {
        Binding(get: { min(max(minutes % 60, 0), 59) },
                set: { minutes = (minutes / 60) * 60 + $0 })
    }

    var body: some View {
        HStack(spacing: 0) {
            Picker("", selection: hour) {
                ForEach(0..<24, id: \.self) { value in
                    Text(String(format: "%02d", value)).tag(value)
                }
            }
            .pickerStyle(.wheel)
            .frame(maxWidth: .infinity)
            .clipped()

            Text(":")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)

            Picker("", selection: minute) {
                ForEach(0..<60, id: \.self) { value in
                    Text(String(format: "%02d", value)).tag(value)
                }
            }
            .pickerStyle(.wheel)
            .frame(maxWidth: .infinity)
            .clipped()
        }
        .frame(height: 132)
        .labelsHidden()
    }
}

/// 星期多选：一排七个圆点 + 「每天 / 工作日 / 周末」三个快捷。
///
/// 顺序按固件 `week` 字段排（0 = 周日在前），不做「周一打头」的本地化——
/// 这一排点下去写进 uci 的就是 `0…6`，顺序和存储一致才不会让人对着数字猜。
struct WeekdayPicker: View {
    @Binding var week: Set<Int>

    private let names = ["日", "一", "二", "三", "四", "五", "六"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                ForEach(0..<7, id: \.self) { day in
                    Button {
                        toggle(day)
                    } label: {
                        Text(names[day])
                            .font(.system(size: 14,
                                          weight: week.contains(day) ? .semibold : .regular))
                            .foregroundStyle(week.contains(day) ? Color.white : Color.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(
                                week.contains(day) ? Color.blue : Color(.secondarySystemFill),
                                in: Circle()
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("周\(names[day])")
                    .accessibilityAddTraits(week.contains(day) ? .isSelected : [])
                }
            }

            HStack(spacing: 8) {
                preset("每天", TimerWindow.everyDay)
                preset("工作日", TimerWindow.workdays)
                preset("周末", TimerWindow.weekend)
            }
        }
    }

    private func toggle(_ day: Int) {
        if week.contains(day) {
            // 最后一天不许取消：空集合写进去等于「永不执行」，而开关还是开的。
            guard week.count > 1 else { return }
            week.remove(day)
        } else {
            week.insert(day)
        }
    }

    private func preset(_ title: String, _ days: Set<Int>) -> some View {
        Button {
            week = days
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(week == days ? Color.white : Color.blue)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    week == days ? Color.blue : Color.blue.opacity(0.12),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}
