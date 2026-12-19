import AppKit
import SwiftUI

struct RuleSettingsView: View {
    @ObservedObject var store: NoteStore

    var body: some View {
        ScrollViewReader { reader in
            settings
                .onChange(of: store.expandedRuleID) { _, id in
                    if let id { reader.scrollTo(id) }
                }
        }
        .frame(width: 370, height: 440)
        .background(ArrowCursorBackground())
        .onAppear {
            DispatchQueue.main.async { NSCursor.arrow.set() }
        }
        .onHover { hovering in
            if hovering { NSCursor.arrow.set() }
        }
    }

    private var displaySettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("便签显示").font(.headline)
            Picker("默认便签", selection: Binding(
                get: { store.defaultProfileID },
                set: { store.setDefaultProfile($0) }
            )) {
                ForEach(store.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    Text("普通窗口")
                    Text("全屏时")
                }
                .foregroundStyle(.secondary)
                displayRow("已关联 App", modes: $store.displaySettings.linked)
                displayRow("未关联 App", modes: $store.displaySettings.unlinked)
            }
            Toggle("在所有桌面显示", isOn: $store.showOnAllSpaces)
        }
        .font(.caption)
        .controlSize(.small)
    }

    private func displayRow(_ title: String, modes: Binding<DisplayModes>) -> some View {
        GridRow {
            Text(title).fixedSize().gridColumnAlignment(.leading)
            Picker(title + " 普通窗口", selection: modes.normal) {
                ForEach(NoteDisplayMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
            Picker(title + " 全屏时", selection: modes.fullscreen) {
                ForEach(FullscreenDisplayMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
        }
    }

    private var softwareRules: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("软件规则").font(.subheadline.weight(.semibold))
                Spacer()
                Button("＋ 添加软件…") {
                    if let id = store.addAppRule() { store.expandedRuleID = id }
                }
                .buttonStyle(.link)
            }
            ForEach(store.rules) { rule in
                DisclosureGroup(isExpanded: Binding(
                    get: { store.expandedRuleID == rule.id },
                    set: { store.expandedRuleID = $0 ? rule.id : nil }
                )) {
                    ruleEditor(rule)
                } label: {
                    Button {
                        store.expandedRuleID = store.expandedRuleID == rule.id ? nil : rule.id
                    } label: {
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: rule.appPath))
                                .resizable().frame(width: 18, height: 18)
                            Text(rule.appName).lineLimit(1)
                            Spacer()
                            Text(rule.enabled ? profileName(for: rule) : "已暂停")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(rule.bundleIdentifier)
                }
                .id(rule.id)
            }
        }
    }

    private func profileName(for rule: AppRule) -> String {
        store.profiles.first(where: { $0.id == rule.profileID })?.name ?? "未关联"
    }

    private func binding<Value>(_ rule: AppRule, _ key: WritableKeyPath<AppRule, Value>) -> Binding<Value> {
        Binding(
            get: { (store.rules.first(where: { $0.id == rule.id }) ?? rule)[keyPath: key] },
            set: { value in store.updateRule(rule.id) { $0[keyPath: key] = value } }
        )
    }

    private func ruleEditor(_ rule: AppRule) -> some View {
        let linked = rule.profileID != nil
        let modes = linked ? store.displaySettings.linked : store.displaySettings.unlinked
        let follow = linked ? "随已关联 App · " : "随未关联 App · "
        return VStack(alignment: .leading, spacing: 8) {
            Picker("关联便签", selection: binding(rule, \.profileID)) {
                Text("未关联").tag(UUID?.none)
                ForEach(store.profiles) { profile in
                    Text(profile.name).tag(Optional(profile.id))
                }
            }
            Picker("普通窗口", selection: binding(rule, \.normalMode)) {
                Text(follow + modes.normal.title).tag(NoteDisplayMode?.none)
                ForEach(NoteDisplayMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(Optional(mode))
                }
            }
            Picker("全屏时", selection: binding(rule, \.fullscreenMode)) {
                Text(follow + modes.fullscreen.title).tag(FullscreenDisplayMode?.none)
                ForEach(FullscreenDisplayMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(Optional(mode))
                }
            }
            HStack {
                Toggle("启用", isOn: binding(rule, \.enabled)).toggleStyle(.switch)
                Spacer()
                Button("移除这条规则", role: .destructive) {
                    store.expandedRuleID = nil
                    store.deleteRule(rule.id)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(9)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
        .font(.caption)
        .controlSize(.small)
    }

    private var settings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                displaySettings
                softwareRules
                Divider()
                Toggle("在菜单栏显示便签图标", isOn: $store.showStatusItem)
                    .font(.caption)
                Toggle("登录时自动启动", isOn: $store.launchAtLogin)
                    .font(.caption)
                if let message = store.launchAtLoginMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Toggle("每天定时显示便签", isOn: $store.dailyReminderEnabled)
                    .font(.caption)
                if store.dailyReminderEnabled {
                    DatePicker("显示时间", selection: Binding(
                        get: { store.dailyReminderTime },
                        set: { store.setDailyReminderTime($0) }
                    ), displayedComponents: .hourAndMinute)
                    .font(.caption)
                    Text("到点直接显示便签；若电脑当时未开启，会在当天首次开机或唤醒时补发。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let message = store.dailyReminderLauncherMessage {
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let message = store.dailyReminderFallbackMessage {
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Picker("任务完成后", selection: $store.completionBehavior) {
                    ForEach(CompletionBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                }
                .pickerStyle(.segmented)
                .font(.caption)
                Toggle("点击任务文字打开链接", isOn: Binding(
                    get: { store.taskLinksEnabled },
                    set: { store.setTaskLinksEnabled($0) }
                ))
                .font(.caption)
                if store.taskLinksEnabled {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("当前便签的任务链接")
                            .font(.caption.weight(.semibold))
                        Text("网址可以省略 https://。没有填写网址的任务仍可正常编辑。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ForEach(taskLines, id: \.index) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.text)
                                    .font(.caption)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    TextField("网址", text: Binding(
                                        get: { store.taskLinks[item.index] ?? "" },
                                        set: { store.setTaskLink($0, for: item.index) }
                                    ))
                                    let link = store.taskLinks[item.index] ?? ""
                                    if !link.isEmpty {
                                        Image(systemName: store.isValidTaskLink(link)
                                              ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                            .foregroundStyle(store.isValidTaskLink(link) ? .green : .orange)
                                            .help(store.isValidTaskLink(link) ? "网址有效" : "请输入有效的网址")
                                    }
                                }
                            }
                        }
                        if taskLines.isEmpty {
                            Text("先在便签正文中写下任务。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(9)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
                }
                Toggle("建议为新 App 创建便签", isOn: $store.suggestionsEnabled)
                    .font(.caption)

                Text("便签")
                    .font(.subheadline.weight(.semibold))
                ForEach(store.profiles) { profile in
                    HStack {
                        Button {
                            store.selectProfile(profile.id)
                        } label: {
                            Image(systemName: store.activeProfileID == profile.id ? "largecircle.fill.circle" : "circle")
                        }
                        .buttonStyle(.plain)
                        TextField("便签名称", text: Binding(
                            get: { store.profiles.first(where: { $0.id == profile.id })?.name ?? profile.name },
                            set: { store.renameProfile(profile.id, to: $0) }
                        ))
                        if profile.id == store.defaultProfileID {
                            Text("默认").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button(role: .destructive) { store.deleteProfile(profile.id) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                            .disabled(!store.canDeleteProfile(profile.id))
                            .help(store.canDeleteProfile(profile.id) ? "删除此便签" : "请先解除此便签的 App 关联")
                        }
                    }
                }
                HStack {
                    TextField("新便签名称", text: $store.newProfileName)
                    Button("添加便签") { store.addProfile() }
                }
                Divider()
                Text("数据安全")
                    .font(.subheadline.weight(.semibold))
                Text("备份包含所有便签文字、背景、App 关联和常用设置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("导出备份…") { store.exportBackup() }
                    Button("从备份恢复…") { store.restoreBackup() }
                }
            }
            .padding(16)
        }
    }

    private var taskLines: [(index: Int, text: String)] {
        store.text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (index, trimmed)
        }
    }
}

private struct ArrowCursorBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ArrowCursorView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ArrowCursorView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .arrow)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
