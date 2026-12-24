import SwiftUI

/// 定时任务总览页（方案 A · 清澈原生蓝卡片仪表盘 + 专属配置页，v3.6.6 从零重写）。
///
/// 严格对齐固件 `/etc/init.d/gl_timer` 与官方网页/App 协议：
/// - 真正的定时执行者是路由器上的 `crond`（配置落 `/etc/config/gl_timer`）；
/// - 展示路由器实时时钟与时区（按路由器时钟运行）；
/// - 主页采用通透卡片仪表盘展示每项任务的模式、时段摘要与 24h 迷你时间轴；
/// - 点击进入独立配置页，Wi-Fi 频段支持「开启 / 关闭（主网 + 访客）」与「切换发射功率」双模式。
struct ScheduleView: View {
    @Environment(AppModel.self) private var model: AppModel

    @State private var refreshing = false
    @State private var busyIDs: Set<String> = []
    @State private var optimisticToggle: [String: Bool] = [:]
    @State private var actionError: String?

    private var state: ScheduleState { model.schedule }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                if let loadErr = state.loadError, !state.loaded {
                    loadErrorCard(loadErr)
                } else {
                    LoadedSwap(loaded: state.loaded) {
                        loadedContent
                    } placeholder: {
                        scheduleSkeleton
                    }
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
        .navigationTitle("定时任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if refreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await manualRefresh() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    .navBarTint()
                    .accessibilityLabel("刷新定时任务")
                }
            }
        }
        .task {
            if !model.schedule.loaded {
                model.schedule.loadError = nil
                // 让出 push 动画首帧再发起首次读取，确保页面进入流畅。
                try? await Task.sleep(for: .milliseconds(260))
                if Task.isCancelled { return }
            }
            await model.refreshSchedule()
        }
    }

    // MARK: - 主体内容

    private var loadedContent: some View {
        VStack(spacing: UI.cardSpacing) {
            routerClockBar

            if let loadErr = state.loadError {
                WifiErrorNote(text: "刷新失败：\(loadErr)") {
                    model.schedule.loadError = nil
                }
            }

            if !state.cronEnabled && state.activeCount > 0 {
                masterOffCard
            }

            if state.ledAvailable {
                windowCard(kind: .led, range: state.led)
            }

            rebootCard
            wifiCard

            if state.screenAvailable {
                windowCard(kind: .screen, range: state.screen)
            }

            if let actionError {
                WifiErrorNote(text: actionError) { self.actionError = nil }
            }
        }
    }

    // MARK: - 路由器时钟状态条

    private var routerClockBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(state.cronEnabled ? WifiPalette.live : WifiPalette.amber)
                .frame(width: 7, height: 7)

            Text(state.routerTimeText.isEmpty ? "已同步路由器时区" : "路由器时间 \(state.routerTimeText)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Spacer(minLength: 6)

            if !state.cronEnabled {
                WifiPill(text: "总开关已关", tone: .neutral)
            } else if !state.routerTimeZone.isEmpty {
                WifiPill(text: state.routerTimeZone, tone: .accent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .modifier(WifiVizSurface(tint: state.cronEnabled ? WifiPalette.accent : WifiPalette.amber,
                                 radius: 14))
    }

    // MARK: - 总开关提醒卡

    private var masterOffCard: some View {
        WifiCard(title: "定时总开关未开启",
                 icon: "exclamationmark.triangle.fill",
                 tint: WifiPalette.amber,
                 pill: WifiPill(text: "未生效", tone: .neutral)) {
            VStack(alignment: .leading, spacing: 10) {
                Text("路由器上的定时服务总开关当前关闭，已启用的计划暂时不会执行。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                WifiPrimaryButton(text: busyIDs.contains("master") ? "正在开启…" : "一键开启定时总开关",
                                  tint: WifiPalette.accent,
                                  enabled: !busyIDs.contains("master")) {
                    Task { await turnOnMaster() }
                }
            }
        }
    }

    // MARK: - 定时重启卡

    private var rebootCard: some View {
        let on = optimisticToggle["reboot"] ?? state.reboot.enabled
        return WifiCard(title: "定时重启",
                        icon: "arrow.trianglehead.2.clockwise.rotate.90",
                        tint: WifiPalette.accent,
                        pill: WifiPill(text: on ? "已启用" : "未启用",
                                       tone: on ? .live : .neutral)) {
            HStack(spacing: 11) {
                NavigationLink {
                    ScheduleRebootPage(config: state.reboot)
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("每周定时重启")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(state.reboot.summary)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                switchControl(id: "reboot", isOn: rebootBinding)
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Wi-Fi 定时卡

    private var wifiCard: some View {
        let enabledCount = state.wifiBands.filter(\.isAnyEnabled).count
        return WifiCard(title: "Wi-Fi 定时",
                        icon: "wifi",
                        tint: WifiPalette.accent,
                        pill: WifiPill(text: state.wifiBands.isEmpty
                                       ? "无可用频段"
                                       : "\(enabledCount) / \(state.wifiBands.count) 启用",
                                       tone: enabledCount > 0 ? .live : .neutral)) {
            if state.wifiBands.isEmpty {
                Text("未检测到可用的无线频段")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(state.wifiBands.enumerated()), id: \.element.id) { index, band in
                        if index > 0 { CardRule() }
                        wifiBandRow(band)
                    }
                }
            }
        }
    }

    private func wifiBandRow(_ band: TimerWifiBand) -> some View {
        let on = optimisticToggle[band.band] ?? band.isAnyEnabled
        let mode = band.effectiveMode
        let toneColor = mode == .powerSwitch ? WifiPalette.amber : WifiPalette.accent

        return HStack(spacing: 11) {
            NavigationLink {
                ScheduleWifiBandPage(band: band,
                                     routerMode: state.routerMode,
                                     lanGuestConflict: state.lanGuestConflict)
            } label: {
                HStack(spacing: 11) {
                    WifiBandTag(text: band.shortTitle,
                                on: on,
                                tint: toneColor,
                                ink: mode == .powerSwitch ? WifiPalette.amber : WifiPalette.ink)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(band.title)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            WifiChip(text: mode.shortTitle,
                                     tint: on ? toneColor : nil,
                                     ink: on ? (mode == .powerSwitch ? WifiPalette.amber : WifiPalette.ink) : nil)
                        }

                        Text(band.activeSummary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                        if on, let barRange = primaryTimelineRange(for: band) {
                            ScheduleMiniTimeline(startMinutes: barRange.start,
                                                 endMinutes: barRange.end,
                                                 color: toneColor)
                                .padding(.top, 1)
                        }
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            switchControl(id: band.band, isOn: wifiQuickBinding(band))
        }
        .padding(.vertical, 8)
    }

    private func primaryTimelineRange(for band: TimerWifiBand) -> (start: Int, end: Int)? {
        switch band.effectiveMode {
        case .powerSwitch:
            guard band.power.enabled else { return nil }
            return (band.power.switchMinutes, band.power.restoreMinutes)
        case .turnOnOff:
            if band.main.enabled { return (band.main.startMinutes, band.main.endMinutes) }
            if band.guestAvailable && band.guest.enabled {
                return (band.guest.startMinutes, band.guest.endMinutes)
            }
            return nil
        }
    }

    // MARK: - LED / 屏幕定时卡

    private func windowCard(kind: ScheduleWindowKind, range: TimerRange) -> some View {
        let on = optimisticToggle[kind.id] ?? range.enabled
        return WifiCard(title: kind.title,
                        icon: kind.icon,
                        tint: WifiPalette.accent,
                        pill: WifiPill(text: on ? "已启用" : "未启用",
                                       tone: on ? .live : .neutral)) {
            HStack(spacing: 11) {
                NavigationLink {
                    ScheduleWindowPage(kind: kind, range: range)
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(kind.rowTitle)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(range.summary())
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            if on {
                                ScheduleMiniTimeline(startMinutes: range.startMinutes,
                                                     endMinutes: range.endMinutes,
                                                     color: WifiPalette.accent)
                                    .padding(.top, 1)
                            }
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                switchControl(id: kind.id, isOn: windowBinding(kind: kind, current: range))
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 加载失败 & 骨架

    private func loadErrorCard(_ text: String) -> some View {
        WifiCard(title: "无法读取定时配置",
                 icon: "exclamationmark.triangle.fill",
                 tint: WifiPalette.danger) {
            VStack(alignment: .leading, spacing: 12) {
                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                WifiPrimaryButton(text: refreshing ? "正在重新读取…" : "重新读取",
                                  tint: WifiPalette.accent,
                                  enabled: !refreshing) {
                    Task { await manualRefresh() }
                }
            }
        }
    }

    private var scheduleSkeleton: some View {
        VStack(spacing: UI.cardSpacing) {
            SkeletonBar(height: 36, radius: 14)

            ForEach(0..<3, id: \.self) { index in
                CardPanel(index == 0 ? "指示灯定时" : (index == 1 ? "定时重启" : "Wi-Fi 定时"),
                          icon: index == 0 ? "lightbulb" : (index == 1 ? "arrow.trianglehead.2.clockwise.rotate.90" : "wifi")) {
                    VStack(spacing: 12) {
                        ForEach(0..<(index == 2 ? 2 : 1), id: \.self) { row in
                            if row > 0 { CardRule() }
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 5) {
                                    SkeletonBar(width: 96, height: 14)
                                    SkeletonBar(width: 156, height: 11)
                                }
                                Spacer(minLength: 8)
                                SkeletonBar(width: 51, height: 31, radius: 15.5)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 快捷开关与交互动作

    @ViewBuilder
    private func switchControl(id: String, isOn: Binding<Bool>) -> some View {
        if busyIDs.contains(id) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 51, height: 31)
        } else {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .blueSwitch()
                .frame(width: 51)
        }
    }

    private var rebootBinding: Binding<Bool> {
        Binding(
            get: { optimisticToggle["reboot"] ?? state.reboot.enabled },
            set: { value in
                guard !busyIDs.contains("reboot") else { return }
                var next = state.reboot
                next.enabled = value
                runQuickAction(id: "reboot", value: value) {
                    await model.saveRebootSchedule(next)
                }
            }
        )
    }

    private func wifiQuickBinding(_ band: TimerWifiBand) -> Binding<Bool> {
        Binding(
            get: { optimisticToggle[band.band] ?? band.isAnyEnabled },
            set: { value in
                guard !busyIDs.contains(band.band) else { return }
                var next = band
                switch next.effectiveMode {
                case .powerSwitch:
                    if value && next.power.isSameTime {
                        actionError = "\(band.title) 切换时刻与恢复时刻相同，请点进去调整时间后再启用。"
                        return
                    }
                    next.power.enabled = value
                case .turnOnOff:
                    if value {
                        if next.main.isSameTime {
                            actionError = "\(band.title) 主网开启与关闭时刻相同，请点进去调整时间后再启用。"
                            return
                        }
                        next.main.enabled = true
                    } else {
                        next.main.enabled = false
                        next.guest.enabled = false
                    }
                }
                runQuickAction(id: band.band, value: value) {
                    await model.saveWifiBandSchedule(next)
                }
            }
        )
    }

    private func windowBinding(kind: ScheduleWindowKind, current: TimerRange) -> Binding<Bool> {
        Binding(
            get: { optimisticToggle[kind.id] ?? current.enabled },
            set: { value in
                guard !busyIDs.contains(kind.id) else { return }
                if value && current.isSameTime {
                    actionError = "\(kind.title)开启与关闭时刻相同，请点进去调整时间后再启用。"
                    return
                }
                var next = current
                next.enabled = value
                runQuickAction(id: kind.id, value: value) {
                    switch kind {
                    case .led: return await model.saveLedSchedule(next)
                    case .screen: return await model.saveScreenSchedule(next)
                    }
                }
            }
        )
    }

    private func runQuickAction(id: String, value: Bool, work: @escaping () async -> String?) {
        actionError = nil
        optimisticToggle[id] = value
        busyIDs.insert(id)
        Task { @MainActor in
            let problem = await work()
            busyIDs.remove(id)
            optimisticToggle.removeValue(forKey: id)
            if let problem {
                actionError = problem
            }
        }
    }

    private func turnOnMaster() async {
        guard !busyIDs.contains("master") else { return }
        actionError = nil
        busyIDs.insert("master")
        let problem = await model.enableScheduleMaster()
        busyIDs.remove("master")
        if let problem { actionError = problem }
    }

    private func manualRefresh() async {
        guard !refreshing else { return }
        refreshing = true
        actionError = nil
        await model.refreshSchedule()
        refreshing = false
    }
}

// MARK: - 定时重启配置页

struct ScheduleRebootPage: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var draft: TimerRebootConfig
    @State private var saving = false
    @State private var errorText: String?

    init(config: TimerRebootConfig) {
        _draft = State(initialValue: config)
    }

    private var hasChanges: Bool { draft != model.schedule.reboot }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                WifiCard(title: "定时重启开关",
                         icon: "power",
                         tint: WifiPalette.accent,
                         pill: WifiPill(text: draft.enabled ? "已开启" : "未开启",
                                        tone: draft.enabled ? .live : .neutral)) {
                    HStack(spacing: 10) {
                        Text("启用每周定时重启")
                            .font(UI.row(.medium))
                        Spacer(minLength: 8)
                        Toggle("", isOn: $draft.enabled)
                            .labelsHidden()
                            .blueSwitch()
                    }
                    .padding(.vertical, 2)
                }

                WifiCard(title: "重启时间",
                         icon: "clock",
                         tint: WifiPalette.accent,
                         trailing: draft.timeText) {
                    ScheduleTimeWheel(minutes: $draft.minutes)
                }

                WifiCard(title: "重复星期",
                         icon: "calendar",
                         tint: WifiPalette.accent,
                         trailing: draft.weekText) {
                    ScheduleWeekPicker(week: $draft.week)
                }

                if let errorText {
                    WifiErrorNote(text: errorText) { self.errorText = nil }
                }

                WifiPrimaryButton(text: saving ? "保存中…" : "保存设置",
                                  tint: WifiPalette.accent,
                                  enabled: !saving && hasChanges) {
                    Task { await save() }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("定时重启")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        errorText = nil
        let problem = await model.saveRebootSchedule(draft)
        saving = false
        if let problem {
            errorText = problem
        } else {
            dismiss()
        }
    }
}

// MARK: - Wi-Fi 频段专属配置页

struct ScheduleWifiBandPage: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private let original: TimerWifiBand
    let routerMode: String
    let lanGuestConflict: Bool

    @State private var draft: TimerWifiBand
    @State private var expanded: PickerSlot?
    @State private var saving = false
    @State private var errorText: String?

    private enum PickerSlot: Equatable {
        case mainStart, mainEnd, guestStart, guestEnd, powerSwitch, powerRestore
    }

    init(band: TimerWifiBand, routerMode: String, lanGuestConflict: Bool) {
        self.original = band
        self.routerMode = routerMode
        self.lanGuestConflict = lanGuestConflict
        _draft = State(initialValue: band)
    }

    private var hasChanges: Bool { draft != original }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                if draft.supportsPowerSwitch {
                    ScheduleModeBar(selection: $draft.mode)
                        .onChange(of: draft.mode) { _, _ in
                            expanded = nil
                            errorText = nil
                        }
                } else {
                    ScheduleInfoStrip(text: "多链路 (MLO) 仅支持定时开启 / 关闭",
                                      tint: WifiPalette.accent)
                }

                timelinePreviewCard

                if draft.effectiveMode == .powerSwitch {
                    powerSwitchCard
                } else {
                    mainWifiCard
                    if draft.guestAvailable {
                        guestWifiCard
                    }
                }

                if let errorText {
                    WifiErrorNote(text: errorText) { self.errorText = nil }
                }

                WifiPrimaryButton(text: saving ? "保存中…" : "保存 \(draft.shortTitle) 定时",
                                  tint: WifiPalette.accent,
                                  enabled: !saving && hasChanges) {
                    Task { await save() }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle("\(draft.title) 定时")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var timelinePreviewCard: some View {
        if draft.effectiveMode == .powerSwitch {
            ScheduleTimelineCard(title: "功率切换时段 (24h)",
                                 tint: WifiPalette.amber,
                                 enabled: draft.power.enabled,
                                 startMinutes: draft.power.switchMinutes,
                                 endMinutes: draft.power.restoreMinutes,
                                 summary: draft.power.enabled ? draft.power.summary : "未启用")
        } else {
            ScheduleTimelineCard(title: "主网络广播时段 (24h)",
                                 tint: WifiPalette.accent,
                                 enabled: draft.main.enabled,
                                 startMinutes: draft.main.startMinutes,
                                 endMinutes: draft.main.endMinutes,
                                 summary: draft.main.enabled ? draft.main.summary() : "主网未启用")
        }
    }

    private var mainWifiCard: some View {
        WifiCard(title: "主 Wi-Fi",
                 icon: "wifi",
                 tint: WifiPalette.accent,
                 pill: WifiPill(text: draft.main.enabled ? "已开启" : "未开启",
                                tone: draft.main.enabled ? .live : .neutral)) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("启用主 Wi-Fi 定时")
                        .font(UI.row(.medium))
                    Spacer(minLength: 8)
                    Toggle("", isOn: $draft.main.enabled)
                        .labelsHidden()
                        .blueSwitch()
                }
                .padding(.vertical, 6)

                if draft.main.enabled {
                    CardRule()
                    timePickerRow(title: "开启时间",
                                  minutes: $draft.main.startMinutes,
                                  slot: .mainStart,
                                  overnight: false,
                                  tint: WifiPalette.accent)
                    CardRule()
                    timePickerRow(title: "关闭时间",
                                  minutes: $draft.main.endMinutes,
                                  slot: .mainEnd,
                                  overnight: draft.main.isOvernight,
                                  tint: WifiPalette.accent)
                    CardRule()
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("重复")
                                .font(UI.row())
                            Spacer()
                            Text(draft.main.weekText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        ScheduleWeekPicker(week: $draft.main.week)
                    }
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private var guestWifiCard: some View {
        WifiCard(title: "访客 Wi-Fi",
                 icon: "person.2.fill",
                 tint: WifiPalette.accent,
                 pill: WifiPill(text: draft.guest.enabled ? "已开启" : "未开启",
                                tone: draft.guest.enabled ? .live : .neutral)) {
            VStack(spacing: 0) {
                if routerMode != "router" {
                    ScheduleInfoStrip(text: "当前路由器工作在非路由模式，访客网络定时不会生效。",
                                      tint: WifiPalette.amber)
                        .padding(.bottom, 8)
                } else if lanGuestConflict {
                    ScheduleInfoStrip(text: "LAN 与访客网段地址冲突，固件将忽略访客 Wi-Fi 定时任务。",
                                      tint: WifiPalette.amber)
                        .padding(.bottom, 8)
                }

                HStack(spacing: 10) {
                    Text("启用访客 Wi-Fi 定时")
                        .font(UI.row(.medium))
                    Spacer(minLength: 8)
                    Toggle("", isOn: $draft.guest.enabled)
                        .labelsHidden()
                        .blueSwitch()
                }
                .padding(.vertical, 6)

                if draft.guest.enabled {
                    CardRule()
                    timePickerRow(title: "开启时间",
                                  minutes: $draft.guest.startMinutes,
                                  slot: .guestStart,
                                  overnight: false,
                                  tint: WifiPalette.accent)
                    CardRule()
                    timePickerRow(title: "关闭时间",
                                  minutes: $draft.guest.endMinutes,
                                  slot: .guestEnd,
                                  overnight: draft.guest.isOvernight,
                                  tint: WifiPalette.accent)
                    CardRule()
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("重复")
                                .font(UI.row())
                            Spacer()
                            Text(draft.guest.weekText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        ScheduleWeekPicker(week: $draft.guest.week)
                    }
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private var powerSwitchCard: some View {
        WifiCard(title: "定时切换发射功率",
                 icon: "bolt.fill",
                 tint: WifiPalette.amber,
                 pill: WifiPill(text: draft.power.enabled ? "已开启" : "未开启",
                                tone: draft.power.enabled ? .accent : .neutral)) {
            VStack(spacing: 0) {
                ScheduleInfoStrip(text: "发射功率按物理频段统一调节，主网络与访客网络会同步生效。",
                                  tint: WifiPalette.accent)
                    .padding(.bottom, 8)

                HStack(spacing: 10) {
                    Text("启用定时切换功率")
                        .font(UI.row(.medium))
                    Spacer(minLength: 8)
                    Toggle("", isOn: $draft.power.enabled)
                        .labelsHidden()
                        .blueSwitch()
                }
                .padding(.vertical, 6)

                if draft.power.enabled {
                    CardRule()
                    timePickerRow(title: "切换时间",
                                  minutes: $draft.power.switchMinutes,
                                  slot: .powerSwitch,
                                  overnight: false,
                                  tint: WifiPalette.amber)

                    powerLevelSelector(title: "切换功率", selection: $draft.power.switchPower)
                        .padding(.bottom, 10)

                    CardRule()
                    timePickerRow(title: "恢复时间",
                                  minutes: $draft.power.restoreMinutes,
                                  slot: .powerRestore,
                                  overnight: draft.power.isOvernight,
                                  tint: WifiPalette.amber)

                    powerLevelSelector(title: "恢复功率", selection: $draft.power.restorePower)
                        .padding(.bottom, 10)

                    CardRule()
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("重复")
                                .font(UI.row())
                            Spacer()
                            Text(draft.power.weekText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        ScheduleWeekPicker(week: $draft.power.week)
                    }
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func powerLevelSelector(title: String, selection: Binding<TimerTxPower>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            HStack(spacing: 7) {
                ForEach(TimerTxPower.allCases) { level in
                    let on = selection.wrappedValue == level
                    Button {
                        selection.wrappedValue = level
                    } label: {
                        Text(level.title)
                            .font(.system(size: 12.5, weight: on ? .semibold : .medium))
                            .foregroundStyle(on ? WifiPalette.ink : .secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(on ? WifiPalette.accent.opacity(0.11) : .clear)
                            }
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(on ? WifiPalette.accent.opacity(0.32)
                                                     : Color.primary.opacity(0.12),
                                                  lineWidth: 0.7)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func timePickerRow(title: String,
                               minutes: Binding<Int>,
                               slot: PickerSlot,
                               overnight: Bool,
                               tint: Color) -> some View {
        let isOpen = expanded == slot
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    expanded = isOpen ? nil : slot
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                        .font(UI.row())
                        .foregroundStyle(.primary)

                    if overnight {
                        WifiChip(text: "次日", tint: tint, ink: tint == WifiPalette.amber ? WifiPalette.amber : WifiPalette.ink)
                    }

                    Spacer(minLength: 6)

                    Text(TimerWeek.hhmm(minutes.wrappedValue))
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(isOpen ? WifiPalette.ink : .primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isOpen ? WifiPalette.accent.opacity(0.12) : Color.primary.opacity(0.05))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(isOpen ? WifiPalette.accent.opacity(0.32) : Color.primary.opacity(0.10),
                                              lineWidth: 0.6)
                        }
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                ScheduleTimeWheel(minutes: minutes)
                    .padding(.bottom, 6)
            }
        }
    }

    private func save() async {
        guard !saving else { return }
        errorText = nil
        if draft.effectiveMode == .powerSwitch {
            if draft.power.enabled && draft.power.isSameTime {
                errorText = "切换时间与恢复时间不能相同。"
                return
            }
        } else {
            if draft.main.enabled && draft.main.isSameTime {
                errorText = "主 Wi-Fi 的开启时间与关闭时间不能相同。"
                return
            }
            if draft.guestAvailable && draft.guest.enabled && draft.guest.isSameTime {
                errorText = "访客 Wi-Fi 的开启时间与关闭时间不能相同。"
                return
            }
        }

        saving = true
        let problem = await model.saveWifiBandSchedule(draft)
        saving = false
        if let problem {
            errorText = problem
        } else {
            dismiss()
        }
    }
}

// MARK: - LED / 屏幕共用配置页

enum ScheduleWindowKind: String, Identifiable {
    case led
    case screen

    var id: String { rawValue }

    var title: String {
        switch self {
        case .led: return "指示灯定时"
        case .screen: return "屏幕定时"
        }
    }

    var rowTitle: String {
        switch self {
        case .led: return "定时切换 LED 开关"
        case .screen: return "定时切换屏幕开关"
        }
    }

    var icon: String {
        switch self {
        case .led: return "lightbulb"
        case .screen: return "display"
        }
    }

    var note: String {
        switch self {
        case .led: return "到「关闭」时刻熄灭路由器面板指示灯，Wi-Fi 与网络照常工作。"
        case .screen: return "到「关闭」时刻熄灭机身屏幕显示，触碰屏幕或到「开启」时刻恢复。"
        }
    }
}

struct ScheduleWindowPage: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    let kind: ScheduleWindowKind
    private let original: TimerRange

    @State private var draft: TimerRange
    @State private var expandedStart = false
    @State private var expandedEnd = false
    @State private var saving = false
    @State private var errorText: String?

    init(kind: ScheduleWindowKind, range: TimerRange) {
        self.kind = kind
        self.original = range
        _draft = State(initialValue: range)
    }

    private var hasChanges: Bool { draft != original }

    var body: some View {
        ScrollView {
            VStack(spacing: UI.cardSpacing) {
                ScheduleTimelineCard(title: "亮起时段 (24h)",
                                     tint: WifiPalette.accent,
                                     enabled: draft.enabled,
                                     startMinutes: draft.startMinutes,
                                     endMinutes: draft.endMinutes,
                                     summary: draft.enabled ? draft.summary() : "未启用")

                WifiCard(title: kind.title,
                         icon: kind.icon,
                         tint: WifiPalette.accent,
                         pill: WifiPill(text: draft.enabled ? "已开启" : "未开启",
                                        tone: draft.enabled ? .live : .neutral)) {
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Text(kind.rowTitle)
                                .font(UI.row(.medium))
                            Spacer(minLength: 8)
                            Toggle("", isOn: $draft.enabled)
                                .labelsHidden()
                                .blueSwitch()
                        }
                        .padding(.vertical, 6)

                        if draft.enabled {
                            CardRule()
                            timeButton(title: "开启时间",
                                       minutes: $draft.startMinutes,
                                       isOpen: $expandedStart,
                                       otherOpen: $expandedEnd,
                                       overnight: false)

                            CardRule()
                            timeButton(title: "关闭时间",
                                       minutes: $draft.endMinutes,
                                       isOpen: $expandedEnd,
                                       otherOpen: $expandedStart,
                                       overnight: draft.isOvernight)

                            CardRule()
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("重复")
                                        .font(UI.row())
                                    Spacer()
                                    Text(draft.weekText)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                ScheduleWeekPicker(week: $draft.week)
                            }
                            .padding(.vertical, 10)
                        }
                    }
                }

                ScheduleInfoStrip(text: kind.note, tint: WifiPalette.accent)

                if let errorText {
                    WifiErrorNote(text: errorText) { self.errorText = nil }
                }

                WifiPrimaryButton(text: saving ? "保存中…" : "保存设置",
                                  tint: WifiPalette.accent,
                                  enabled: !saving && hasChanges) {
                    Task { await save() }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, UI.pagePadding)
            .padding(.top, UI.pageTopPadding)
            .padding(.bottom, UI.pageBottomPadding)
            .background(ScrollBounceTuning())
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScrollBackground()
        .primaryButtons()
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func timeButton(title: String,
                            minutes: Binding<Int>,
                            isOpen: Binding<Bool>,
                            otherOpen: Binding<Bool>,
                            overnight: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    let next = !isOpen.wrappedValue
                    isOpen.wrappedValue = next
                    if next { otherOpen.wrappedValue = false }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                        .font(UI.row())
                        .foregroundStyle(.primary)
                    if overnight {
                        WifiChip(text: "次日", tint: WifiPalette.accent, ink: WifiPalette.ink)
                    }
                    Spacer(minLength: 6)
                    Text(TimerWeek.hhmm(minutes.wrappedValue))
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(isOpen.wrappedValue ? WifiPalette.ink : .primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isOpen.wrappedValue ? WifiPalette.accent.opacity(0.12) : Color.primary.opacity(0.05))
                        }
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen.wrappedValue {
                ScheduleTimeWheel(minutes: minutes)
                    .padding(.bottom, 6)
            }
        }
    }

    private func save() async {
        guard !saving else { return }
        errorText = nil
        if draft.enabled && draft.isSameTime {
            errorText = "开启时间与关闭时间不能相同。"
            return
        }
        saving = true
        let problem: String?
        switch kind {
        case .led: problem = await model.saveLedSchedule(draft)
        case .screen: problem = await model.saveScreenSchedule(draft)
        }
        saving = false
        if let problem {
            errorText = problem
        } else {
            dismiss()
        }
    }
}

// MARK: - 共享可视化组件

/// 24 小时迷你时间轴（主页卡片使用）。
private struct ScheduleMiniTimeline: View {
    let startMinutes: Int
    let endMinutes: Int
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let s = CGFloat(min(max(startMinutes, 0), 1440)) / 1440.0
            let e = CGFloat(min(max(endMinutes, 0), 1440)) / 1440.0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))

                if endMinutes >= startMinutes {
                    Capsule()
                        .fill(color.opacity(0.85))
                        .frame(width: max((e - s) * w, 4))
                        .offset(x: s * w)
                } else {
                    Capsule()
                        .fill(color.opacity(0.85))
                        .frame(width: max((1 - s) * w, 4))
                        .offset(x: s * w)
                    Capsule()
                        .fill(color.opacity(0.85))
                        .frame(width: max(e * w, 4))
                }
            }
        }
        .frame(height: 5)
    }
}

/// 24 小时完整时间轴预览卡（配置页顶部使用）。
private struct ScheduleTimelineCard: View {
    let title: String
    let tint: Color
    let enabled: Bool
    let startMinutes: Int
    let endMinutes: Int
    let summary: String

    var body: some View {
        WifiCard(title: title, icon: "chart.bar.xaxis", tint: tint) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(summary)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(enabled ? .primary : .secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                }

                ScheduleMiniTimeline(startMinutes: startMinutes,
                                     endMinutes: endMinutes,
                                     color: enabled ? tint : Color.secondary.opacity(0.35))

                HStack {
                    Text("00:00")
                    Spacer()
                    Text("06:00")
                    Spacer()
                    Text("12:00")
                    Spacer()
                    Text("18:00")
                    Spacer()
                    Text("24:00")
                }
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            }
            .padding(11)
            .modifier(WifiVizSurface(tint: tint, radius: 13))
        }
    }
}

/// 顶部浮起胶囊切换条（参考 `WifiModeBar`，用于切换「开启 / 关闭」与「切换发射功率」）。
private struct ScheduleModeBar: View {
    @Binding var selection: TimerWifiMode

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let store = BackgroundImageStore.shared
        let bgOn = store.isOn
        let fillAlpha = store.surfaceFillAlpha
        let dark = colorScheme == .dark
        let activeFill = dark ? WifiPalette.accent.opacity(0.22) : Color.white.opacity(max(0.16, fillAlpha))
        let activeBorder = dark ? WifiPalette.ink.opacity(0.28) : WifiPalette.accent.opacity(0.16)
        let trayColor = dark ? Color(.secondarySystemGroupedBackground) : Color(red: 0.945, green: 0.961, blue: 0.978)

        return HStack(spacing: 3) {
            ForEach(TimerWifiMode.allCases) { mode in
                let on = selection == mode
                Button {
                    if selection != mode {
                        withAnimation(.easeInOut(duration: 0.18)) { selection = mode }
                    }
                } label: {
                    Text(mode.title)
                        .font(.system(size: 13, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? WifiPalette.ink : .secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background {
                            RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                                .fill(on ? activeFill : .clear)
                        }
                        .overlay {
                            if on {
                                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                                    .strokeBorder(activeBorder, lineWidth: 0.6)
                            }
                        }
                        .shadow(color: on && !dark && !bgOn ? Color.black.opacity(0.06) : .clear,
                                radius: 3, y: 1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background {
            AdaptiveFill(shape: RoundedRectangle(cornerRadius: 13, style: .continuous), color: trayColor)
        }
        .overlay {
            AdaptiveBorder(shape: RoundedRectangle(cornerRadius: 13, style: .continuous),
                           width: 0.6, strength: 0.35)
        }
    }
}

/// 轻提示横幅（遵循清透细边风格）。
private struct ScheduleInfoStrip: View {
    let text: String
    var tint: Color = WifiPalette.accent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background { shape.fill(tint.opacity(0.08)) }
        .overlay { shape.strokeBorder(tint.opacity(0.18), lineWidth: 0.6) }
    }
}

/// 24 小时时间轮盘（始终按路由器 24h 格式，不受手机 12/24h 系统设置影响）。
private struct ScheduleTimeWheel: View {
    @Binding var minutes: Int

    private var hour: Binding<Int> {
        Binding(get: { min(max(minutes / 60, 0), 23) },
                set: { minutes = $0 * 60 + (minutes % 60) })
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
        .frame(height: 128)
        .labelsHidden()
    }
}

/// 星期多选（0 = 周日在前，与固件 `week` 字段完全对应）。
private struct ScheduleWeekPicker: View {
    @Binding var week: Set<Int>

    private let names = ["日", "一", "二", "三", "四", "五", "六"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                ForEach(0..<7, id: \.self) { day in
                    let on = week.contains(day)
                    Button {
                        toggle(day)
                    } label: {
                        Text(names[day])
                            .font(.system(size: 13.5, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .background {
                                Circle().fill(on ? WifiPalette.accent : Color.primary.opacity(0.06))
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("周\(names[day])")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }

            HStack(spacing: 8) {
                preset("每天", TimerWeek.everyDay)
                preset("工作日", TimerWeek.workdays)
                preset("周末", TimerWeek.weekend)
            }
        }
    }

    private func toggle(_ day: Int) {
        if week.contains(day) {
            guard week.count > 1 else { return }
            week.remove(day)
        } else {
            week.insert(day)
        }
    }

    private func preset(_ title: String, _ days: Set<Int>) -> some View {
        let on = week == days
        return Button {
            week = days
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(on ? Color.white : WifiPalette.ink)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background {
                    Capsule().fill(on ? WifiPalette.accent : WifiPalette.accent.opacity(0.10))
                }
                .overlay {
                    if !on {
                        Capsule().strokeBorder(WifiPalette.accent.opacity(0.20), lineWidth: 0.6)
                    }
                }
        }
        .buttonStyle(.plain)
    }
}
