import AppKit
import ImageIO
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct NoteProfile: Identifiable, Codable {
    var id: UUID
    var name: String
    var text: String
    var imageData: Data?
    var imageOpacity: Double
    // Optional fields keep profiles from earlier builds readable.
    var imageLayout: ImageLayout? = nil
    var imageZoom: Double? = nil
    var imageOffsetX: Double? = nil
    var imageOffsetY: Double? = nil
    var imageBrightness: Double? = nil
    var overlayOpacity: Double? = nil
    var appearanceMode: AppearanceMode? = nil
    var glassOpacity: Double? = nil
    var textColor: CodableColor? = nil
    var textColorMode: TextColorMode? = nil
    var imageBlur: Double? = nil
    var cornerRadius: Double? = nil
    var solidColor: CodableColor? = nil
    var glassStyle: GlassStyle? = nil
    var completedLineIndexes: [Int]? = nil
    var textLocked: Bool? = nil
    var taskLinksEnabled: Bool? = nil
    var taskLinks: [TaskLink]? = nil
}

struct TaskLink: Codable, Equatable {
    var lineIndex: Int
    var url: String
}

struct CodableColor: Codable, Equatable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

    init(_ color: NSColor) {
        let rgb = color.usingColorSpace(.deviceRGB) ?? .white
        red = Double(rgb.redComponent)
        green = Double(rgb.greenComponent)
        blue = Double(rgb.blueComponent)
        alpha = Double(rgb.alphaComponent)
    }

    var nsColor: NSColor {
        NSColor(deviceRed: red, green: green, blue: blue, alpha: alpha)
    }
}

enum AppearanceMode: String, Codable {
    case glass, image, solid
}

enum GlassStyle: String, Codable {
    case dark, light
}

enum TextColorMode: String, Codable {
    case automatic, suggested, custom
}

enum CompletionBehavior: String, CaseIterable {
    case strikethrough, delete

    var title: String {
        switch self {
        case .strikethrough: "划掉文字"
        case .delete: "直接删除"
        }
    }
}

enum ImageLayout: String, Codable, CaseIterable {
    case fill, fit, stretch
    var title: String {
        switch self {
        case .fill: "铺满（裁剪）"
        case .fit: "完整显示"
        case .stretch: "拉伸"
        }
    }
}

struct AppRule: Identifiable, Codable {
    var id: UUID
    var bundleIdentifier: String
    var appName: String
    var appPath: String
    var profileID: UUID?
    var enabled: Bool
    // Optional so rules saved by the previous build still decode as manual rules.
    var source: RuleSource?
    var normalMode: NoteDisplayMode?
    var fullscreenMode: FullscreenDisplayMode?
    // Legacy rules stored only the per-App full-screen permission.
    var showInFullscreen: Bool?

    mutating func migrateFullscreen(docking: Bool) {
        guard let showInFullscreen else { return }
        if fullscreenMode == nil {
            fullscreenMode = showInFullscreen ? (docking ? .docked : .visible) : .hidden
        }
        self.showInFullscreen = nil
    }
}

enum RuleSource: String, Codable { case manual, suggested }

struct AppSuggestion: Identifiable {
    var id: String { bundleIdentifier }
    var bundleIdentifier: String
    var appName: String
    var appPath: String
}

private struct NoteBackup: Codable {
    var formatVersion: Int
    var exportedAt: Date
    var profiles: [NoteProfile]
    var rules: [AppRule]
    var preferences: BackupPreferences? = nil
}

private struct BackupPreferences: Codable {
    var displaySettings: DisplaySettings?
    var defaultProfileID: UUID?
    var alwaysOnTop: Bool?
    var showOnAllSpaces: Bool
    var showStatusItem: Bool
    var defaultShowInFullscreen: Bool?
    var suggestionsEnabled: Bool
    var completionBehavior: String
    var ignoredSuggestionIDs: [String]
    var windowFrame: String?
    var dailyReminderEnabled: Bool? = nil
    var dailyReminderMinuteOfDay: Int? = nil
    var dockAssociatedApps: Bool? = nil
}

enum EdgeDockSide {
    case left
    case right
}

@MainActor
final class NoteStore: ObservableObject {
    private enum Keys {
        static let alwaysOnTop = "alwaysOnTop"
        static let displaySettings = "displaySettings"
        static let defaultProfileID = "defaultProfileID"
        static let showOnAllSpaces = "showOnAllSpaces"
        static let dockAssociatedApps = "dockAssociatedApps"
        static let showStatusItem = "showStatusItem"
        static let completionBehavior = "completionBehavior"
        static let defaultShowInFullscreen = "defaultShowInFullscreen"
        static let suggestionsEnabled = "suggestionsEnabled"
        static let ignoredSuggestionIDs = "ignoredSuggestionIDs"
        static let profiles = "profiles"
        static let profilesBackup = "profilesBackup"
        static let appRules = "appRules"
        static let appRulesBackup = "appRulesBackup"
        static let windowFrame = "noteWindowFrame"
        static let dailyReminderEnabled = "dailyReminderEnabled"
        static let dailyReminderMinuteOfDay = "dailyReminderMinuteOfDay"
        static let lastDailyReminderDelivery = "lastDailyReminderDelivery"

        // Keys used only when importing data from the original MVP.
        static let legacyText = "noteText"
        static let legacyBackgroundImage = "backgroundImage"
        static let legacyImageOpacity = "imageOpacity"
    }

    weak var panelWindow: NSWindow?
    var windowBehaviorChanged: (() -> Void)?
    var statusItemVisibilityChanged: (() -> Void)?
    var noteHiddenByUser: (() -> Void)?
    var dailyReminderChanged: (() -> Void)?
    var editorSnapshot: (() -> (UUID, String)?)?
    var clearTransientTaskUndo: (() -> Void)?
    var performTransientTaskUndo: (() -> Bool)?
    @Published var isHovering = false
    @Published var showingAppearance = false
    @Published var expandedRuleID: UUID?
    @Published var showingSettings = false {
        didSet {
            if oldValue && !showingSettings {
                expandedRuleID = nil
                Task { @MainActor [weak self] in self?.windowBehaviorChanged?() }
            }
        }
    }
    @Published private(set) var edgeDockSide: EdgeDockSide?
    @Published private(set) var backgroundRenderingSuspended = false
    @Published private(set) var backgroundRenderRevision = 0
    @Published var displaySettings: DisplaySettings {
        didSet {
            persistDisplaySettings()
            windowBehaviorChanged?()
        }
    }
    @Published var showOnAllSpaces: Bool {
        didSet {
            defaults.set(showOnAllSpaces, forKey: Keys.showOnAllSpaces)
            windowBehaviorChanged?()
        }
    }
    @Published var showStatusItem: Bool {
        didSet {
            defaults.set(showStatusItem, forKey: Keys.showStatusItem)
            statusItemVisibilityChanged?()
        }
    }
    @Published var launchAtLogin: Bool {
        didSet { updateLaunchAtLoginRegistration() }
    }
    @Published var dailyReminderEnabled: Bool {
        didSet {
            defaults.set(dailyReminderEnabled, forKey: Keys.dailyReminderEnabled)
            if dailyReminderEnabled && !launchAtLogin {
                launchAtLogin = true
            }
            updateDailyReminderLauncher()
            dailyReminderChanged?()
        }
    }
    @Published private(set) var dailyReminderMinuteOfDay: Int {
        didSet {
            defaults.set(dailyReminderMinuteOfDay, forKey: Keys.dailyReminderMinuteOfDay)
            updateDailyReminderLauncher()
            dailyReminderChanged?()
        }
    }
    @Published var completionBehavior: CompletionBehavior {
        didSet { defaults.set(completionBehavior.rawValue, forKey: Keys.completionBehavior) }
    }
    @Published private(set) var launchAtLoginMessage: String?
    @Published var dailyReminderFallbackMessage: String?
    @Published private(set) var dailyReminderLauncherMessage: String?
    @Published var newProfileName = ""
    @Published var suggestion: AppSuggestion?
    @Published var suggestionsEnabled: Bool {
        didSet {
            defaults.set(suggestionsEnabled, forKey: Keys.suggestionsEnabled)
            if !suggestionsEnabled { suggestionTask?.cancel(); suggestion = nil }
        }
    }
    @Published private(set) var profiles: [NoteProfile] {
        didSet { if !deferringTextPersistence { persistProfiles() } }
    }
    @Published private(set) var rules: [AppRule] { didSet { persistRules() } }
    @Published private(set) var activeProfileID: UUID

    private let defaults: UserDefaults
    private var suggestionTask: Task<Void, Never>?
    private var lastActivatedBundleID: String?
    private var ignoredSuggestionIDs: Set<String>
    private var snoozedSuggestionIDs = Set<String>()
    private var imageCache: [UUID: NSImage] = [:]
    private var backgroundDecodePixelLimit = 1536
    private var deferringTextPersistence = false
    private var textPersistenceTask: Task<Void, Never>?
    private var updatingLaunchAtLogin = false

    @Published private(set) var defaultProfileID: UUID {
        didSet { defaults.set(defaultProfileID.uuidString, forKey: Keys.defaultProfileID) }
    }
    var activeProfile: NoteProfile { profiles.first { $0.id == activeProfileID } ?? profiles[0] }
    var text: String { activeProfile.text }
    var completedLineIndexes: Set<Int> { Set(activeProfile.completedLineIndexes ?? []) }
    var isTextLocked: Bool { activeProfile.textLocked ?? false }
    var taskLinksEnabled: Bool { activeProfile.taskLinksEnabled ?? false }
    var taskLinks: [Int: String] {
        (activeProfile.taskLinks ?? []).reduce(into: [:]) { result, link in
            result[link.lineIndex] = link.url
        }
    }
    var imageData: Data? { activeProfile.imageData }
    var backgroundImage: NSImage? {
        let profile = activeProfile
        guard let data = profile.imageData else { return nil }
        if let cached = imageCache[profile.id] { return cached }
        let image = Self.displayImage(from: data, maxPixelSize: backgroundDecodePixelLimit)
        imageCache[profile.id] = image
        return image
    }
    var imageOpacity: Double { activeProfile.imageOpacity }
    var imageLayout: ImageLayout { activeProfile.imageLayout ?? .fill }
    var imageZoom: Double { activeProfile.imageZoom ?? 1 }
    var imageOffsetX: Double { activeProfile.imageOffsetX ?? 0 }
    var imageOffsetY: Double { activeProfile.imageOffsetY ?? 0 }
    var imageBrightness: Double { activeProfile.imageBrightness ?? 1 }
    var overlayOpacity: Double { activeProfile.overlayOpacity ?? 0.16 }
    var imageBlur: Double { activeProfile.imageBlur ?? 0 }
    var cornerRadius: Double { activeProfile.cornerRadius ?? 18 }
    var solidColor: NSColor {
        activeProfile.solidColor?.nsColor ?? NSColor(deviceRed: 0.12, green: 0.14, blue: 0.18, alpha: 1)
    }
    var appearanceMode: AppearanceMode {
        activeProfile.appearanceMode ?? (activeProfile.imageData == nil ? .glass : .image)
    }
    var glassOpacity: Double { activeProfile.glassOpacity ?? 1 }
    var glassStyle: GlassStyle { activeProfile.glassStyle ?? .dark }
    var textColorMode: TextColorMode { activeProfile.textColorMode ?? .custom }
    var textColor: NSColor {
        textColorMode == .automatic ? (recommendedTextColors.first ?? .white) :
            (activeProfile.textColor?.nsColor ?? .white)
    }
    var visibleBackgroundImage: NSImage? {
        appearanceMode == .image && !backgroundRenderingSuspended ? backgroundImage : nil
    }
    var recommendedTextColors: [NSColor] {
        if appearanceMode == .solid {
            return Self.coordinatedTextColors(for: solidColor)
        }
        if appearanceMode == .glass {
            let estimatedBackground = glassStyle == .light
                ? NSColor(deviceRed: 0.88, green: 0.90, blue: 0.94, alpha: 1)
                : NSColor(deviceRed: 0.12, green: 0.14, blue: 0.18, alpha: 1)
            return Self.coordinatedTextColors(for: estimatedBackground)
        }
        guard appearanceMode == .image, let image = backgroundImage else {
            return [
                NSColor(deviceRed: 1, green: 1, blue: 1, alpha: 1),
                NSColor(deviceRed: 0.94, green: 0.96, blue: 1, alpha: 1),
                NSColor(deviceRed: 1, green: 0.96, blue: 0.91, alpha: 1),
                NSColor(deviceRed: 0.86, green: 0.88, blue: 0.92, alpha: 1)
            ]
        }
        return Self.palette(for: image, brightness: imageBrightness, overlay: overlayOpacity)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let oldDocking = defaults.object(forKey: Keys.dockAssociatedApps) as? Bool ?? true
        let savedDisplay = defaults.data(forKey: Keys.displaySettings).flatMap {
            try? JSONDecoder().decode(DisplaySettings.self, from: $0)
        }
        let hasOldSettings = [Keys.profiles, Keys.profilesBackup, Keys.legacyText, Keys.appRules,
                              Keys.alwaysOnTop, Keys.dockAssociatedApps, Keys.defaultShowInFullscreen]
            .contains { defaults.object(forKey: $0) != nil }
        if let savedDisplay {
            displaySettings = savedDisplay
        } else if hasOldSettings {
            displaySettings = .legacy(pinned: defaults.object(forKey: Keys.alwaysOnTop) as? Bool ?? true,
                                      docked: oldDocking,
                                      showInFullscreen: defaults.object(forKey: Keys.defaultShowInFullscreen) as? Bool ?? true)
        } else {
            displaySettings = DisplaySettings()
        }
        showOnAllSpaces = defaults.object(forKey: Keys.showOnAllSpaces) as? Bool ?? true
        showStatusItem = defaults.object(forKey: Keys.showStatusItem) as? Bool ?? true
        let loginStatus = SMAppService.mainApp.status
        launchAtLogin = loginStatus == .enabled || loginStatus == .requiresApproval
        launchAtLoginMessage = loginStatus == .requiresApproval ? "需要在系统设置的登录项中批准" : nil
        dailyReminderEnabled = defaults.object(forKey: Keys.dailyReminderEnabled) as? Bool ?? false
        let savedReminderMinute = defaults.object(forKey: Keys.dailyReminderMinuteOfDay) as? Int ?? 9 * 60
        dailyReminderMinuteOfDay = min(max(savedReminderMinute, 0), 23 * 60 + 59)
        completionBehavior = CompletionBehavior(rawValue: defaults.string(forKey: Keys.completionBehavior) ?? "") ?? .strikethrough
        suggestionsEnabled = defaults.object(forKey: Keys.suggestionsEnabled) as? Bool ?? true
        ignoredSuggestionIDs = Set(defaults.stringArray(forKey: Keys.ignoredSuggestionIDs) ?? [])
        let loadedProfiles: [NoteProfile]
        if let data = defaults.data(forKey: Keys.profiles),
           let saved = Self.decodeProfiles(from: data) {
            loadedProfiles = saved
        } else if let backupData = defaults.data(forKey: Keys.profilesBackup),
                  let saved = Self.decodeProfiles(from: backupData) {
            loadedProfiles = saved
            defaults.set(backupData, forKey: Keys.profiles)
        } else {
            // Import the original MVP note on first launch after this upgrade.
            loadedProfiles = [NoteProfile(id: UUID(), name: "今日总计划",
                text: defaults.string(forKey: Keys.legacyText) ?? "今天：\n- 算法\n- Java\n- 作业",
                imageData: defaults.data(forKey: Keys.legacyBackgroundImage),
                imageOpacity: defaults.object(forKey: Keys.legacyImageOpacity) as? Double ?? 0.65)]
        }
        profiles = loadedProfiles
        let profileIDs = Set(loadedProfiles.map(\.id))
        let savedDefault = defaults.string(forKey: Keys.defaultProfileID).flatMap(UUID.init(uuidString:))
        let defaultID = savedDefault.flatMap { profileIDs.contains($0) ? $0 : nil } ?? loadedProfiles[0].id
        defaultProfileID = defaultID
        var loadedRules: [AppRule]
        if let data = defaults.data(forKey: Keys.appRules),
           let saved = Self.decodeRules(from: data, validProfileIDs: profileIDs) {
            loadedRules = saved
        } else if let backupData = defaults.data(forKey: Keys.appRulesBackup),
                  let saved = Self.decodeRules(from: backupData, validProfileIDs: profileIDs) {
            loadedRules = saved
            defaults.set(backupData, forKey: Keys.appRules)
        } else {
            loadedRules = []
        }
        let needsMigration = loadedRules.contains { $0.showInFullscreen != nil }
        for index in loadedRules.indices {
            loadedRules[index].migrateFullscreen(docking: oldDocking)
        }
        rules = loadedRules
        activeProfileID = defaultID
        if defaults.data(forKey: Keys.profiles) == nil { persistProfiles() }
        if savedDisplay == nil { persistDisplaySettings() }
        if needsMigration { persistRules() }
        if dailyReminderEnabled && !launchAtLogin {
            launchAtLogin = true
        }
        updateDailyReminderLauncher()
    }

    func setText(_ value: String, for profileID: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == profileID }),
              profiles[index].text != value else { return }
        let oldText = profiles[index].text
        let lineMapping = Self.lineIndexMapping(oldText: oldText, newText: value)
        let reconciled = Set(profiles[index].completedLineIndexes ?? []).compactMap { lineMapping[$0] }
        let reconciledLinks = (profiles[index].taskLinks ?? []).compactMap { link -> TaskLink? in
            guard let newIndex = lineMapping[link.lineIndex] else { return nil }
            return TaskLink(lineIndex: newIndex, url: link.url)
        }
        deferringTextPersistence = true
        profiles[index].text = value
        profiles[index].completedLineIndexes = reconciled.sorted()
        profiles[index].taskLinks = reconciledLinks.sorted { $0.lineIndex < $1.lineIndex }
        deferringTextPersistence = false
        textPersistenceTask?.cancel()
        textPersistenceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.persistProfiles()
        }
    }

    func flushText() {
        if let (id, value) = editorSnapshot?() { setText(value, for: id) }
        guard textPersistenceTask != nil else { return }
        textPersistenceTask?.cancel()
        textPersistenceTask = nil
        persistProfiles()
    }
    func hideNote() {
        flushText()
        clearTransientTaskUndo?()
        suspendBackgroundRendering()
        showingAppearance = false
        showingSettings = false
        noteHiddenByUser?()
        panelWindow?.orderOut(nil)
    }

    func suspendBackgroundRendering() {
        guard !backgroundRenderingSuspended || !imageCache.isEmpty else { return }
        backgroundRenderingSuspended = true
        imageCache.removeAll(keepingCapacity: true)
    }

    func resumeBackgroundRendering() {
        guard backgroundRenderingSuspended else { return }
        backgroundRenderingSuspended = false
    }

    func handleMemoryPressure() {
        if backgroundRenderingSuspended || appearanceMode != .image {
            imageCache.removeAll(keepingCapacity: true)
            return
        }
        guard backgroundDecodePixelLimit > 1024 else { return }
        backgroundDecodePixelLimit = 1024
        imageCache.removeAll(keepingCapacity: true)
        backgroundRenderRevision &+= 1
    }
    func toggleCompletedLine(_ lineIndex: Int) {
        updateActive { profile in
            var completed = Set(profile.completedLineIndexes ?? [])
            if !completed.insert(lineIndex).inserted { completed.remove(lineIndex) }
            profile.completedLineIndexes = completed.sorted()
        }
    }

    func toggleTextLock() {
        flushText()
        clearTransientTaskUndo?()
        updateActive { $0.textLocked = !($0.textLocked ?? false) }
    }

    func setTaskLinksEnabled(_ enabled: Bool) {
        flushText()
        updateActive { $0.taskLinksEnabled = enabled }
    }

    var dailyReminderTime: Date {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .minute, value: dailyReminderMinuteOfDay,
                             to: startOfToday) ?? startOfToday
    }

    func setDailyReminderTime(_ date: Date) {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else { return }
        let value = min(max(hour * 60 + minute, 0), 23 * 60 + 59)
        guard value != dailyReminderMinuteOfDay else { return }
        dailyReminderMinuteOfDay = value
    }

    func dailyReminderIsDue(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard dailyReminderEnabled else { return false }
        if let lastDelivery = defaults.object(forKey: Keys.lastDailyReminderDelivery) as? Date,
           calendar.isDate(lastDelivery, inSameDayAs: date) {
            return false
        }
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else { return false }
        return hour * 60 + minute >= dailyReminderMinuteOfDay
    }

    func markDailyReminderDelivered(at date: Date = Date()) {
        defaults.set(date, forKey: Keys.lastDailyReminderDelivery)
    }

    private func updateDailyReminderLauncher() {
        dailyReminderLauncherMessage = DailyReminderLauncher.update(
            enabled: dailyReminderEnabled,
            minuteOfDay: dailyReminderMinuteOfDay
        )
    }

    func setTaskLink(_ value: String, for lineIndex: Int) {
        setTaskLink(value, for: lineIndex, profileID: activeProfileID)
    }

    func setTaskLink(_ value: String, for lineIndex: Int, profileID: UUID) {
        guard lineIndex >= 0 else { return }
        guard let profileIndex = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        var links = profiles[profileIndex].taskLinks ?? []
        links.removeAll { $0.lineIndex == lineIndex }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            links.append(TaskLink(lineIndex: lineIndex, url: trimmed))
        }
        profiles[profileIndex].taskLinks = links.sorted { $0.lineIndex < $1.lineIndex }
    }

    func openTaskLink(at lineIndex: Int) {
        guard taskLinksEnabled,
              let value = taskLinks[lineIndex],
              let url = Self.webURL(from: value) else { return }
        NSWorkspace.shared.open(url)
    }

    func isValidTaskLink(_ value: String) -> Bool {
        Self.webURL(from: value) != nil
    }

    private func updateLaunchAtLoginRegistration() {
        guard !updatingLaunchAtLogin else { return }
        let service = SMAppService.mainApp
        do {
            if launchAtLogin {
                if service.status == .notRegistered { try service.register() }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
            launchAtLoginMessage = service.status == .requiresApproval
                ? "需要在系统设置的登录项中批准" : nil
        } catch {
            launchAtLoginMessage = "无法修改登录项：\(error.localizedDescription)"
            updatingLaunchAtLogin = true
            launchAtLogin = service.status == .enabled || service.status == .requiresApproval
            updatingLaunchAtLogin = false
        }
    }

    private static func lineIndexMapping(oldText: String, newText: String) -> [Int: Int] {
        let oldLines = oldText.components(separatedBy: "\n")
        let newLines = newText.components(separatedBy: "\n")
        let rows = oldLines.count, columns = newLines.count
        var table = Array(repeating: Array(repeating: 0, count: columns + 1), count: rows + 1)
        if rows > 0 && columns > 0 {
            for oldIndex in stride(from: rows - 1, through: 0, by: -1) {
                for newIndex in stride(from: columns - 1, through: 0, by: -1) {
                    table[oldIndex][newIndex] = oldLines[oldIndex] == newLines[newIndex]
                        ? table[oldIndex + 1][newIndex + 1] + 1
                        : max(table[oldIndex + 1][newIndex], table[oldIndex][newIndex + 1])
                }
            }
        }
        var result: [Int: Int] = [:], oldIndex = 0, newIndex = 0
        while oldIndex < rows && newIndex < columns {
            if oldLines[oldIndex] == newLines[newIndex] {
                result[oldIndex] = newIndex
                oldIndex += 1; newIndex += 1
            } else if table[oldIndex + 1][newIndex] >= table[oldIndex][newIndex + 1] {
                oldIndex += 1
            } else {
                newIndex += 1
            }
        }
        // Keep metadata on a line whose wording changed in place. Exact matches
        // remain the anchors, so inserting or deleting other lines still shifts
        // their task state and links to the correct indexes.
        let anchors = [(-1, -1)] + result.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            + [(rows, columns)]
        for pairIndex in 0..<(anchors.count - 1) {
            let previous = anchors[pairIndex]
            let next = anchors[pairIndex + 1]
            let oldCount = next.0 - previous.0 - 1
            let newCount = next.1 - previous.1 - 1
            guard oldCount > 0, oldCount == newCount else { continue }
            for offset in 1...oldCount {
                result[previous.0 + offset] = previous.1 + offset
            }
        }
        return result
    }

    private static func webURL(from value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host?.isEmpty == false else { return nil }
        return components.url
    }
    func setImageOpacity(_ value: Double) { updateActive { $0.imageOpacity = value } }
    func setImageLayout(_ value: ImageLayout) { updateActive { $0.imageLayout = value } }
    func setImageZoom(_ value: Double) {
        updateActive { $0.imageZoom = value }
        if let panelWindow { updateBackgroundDecodeLimit(for: panelWindow) }
    }
    func setImageOffsetX(_ value: Double) { updateActive { $0.imageOffsetX = value } }
    func setImageOffsetY(_ value: Double) { updateActive { $0.imageOffsetY = value } }
    func setImageBrightness(_ value: Double) { updateActive { $0.imageBrightness = value } }
    func setOverlayOpacity(_ value: Double) { updateActive { $0.overlayOpacity = value } }
    func setImageBlur(_ value: Double) { updateActive { $0.imageBlur = value } }
    func setCornerRadius(_ value: Double) { updateActive { $0.cornerRadius = value } }
    func setSolidColor(_ color: NSColor) { updateActive { $0.solidColor = CodableColor(color) } }
    func setAppearanceMode(_ mode: AppearanceMode) {
        guard mode != .image || imageData != nil else { return }
        updateActive { $0.appearanceMode = mode }
    }
    func setGlassOpacity(_ value: Double) { updateActive { $0.glassOpacity = value } }
    func setGlassStyle(_ style: GlassStyle) { updateActive { $0.glassStyle = style } }
    func setTextColorMode(_ mode: TextColorMode) { updateActive { $0.textColorMode = mode } }
    func setTextColor(_ color: NSColor, mode: TextColorMode = .custom) {
        updateActive { $0.textColor = CodableColor(color); $0.textColorMode = mode }
    }
    func removeImage() {
        imageCache.removeValue(forKey: activeProfileID)
        updateActive { $0.imageData = nil; $0.appearanceMode = .glass }
    }

    private func updateActive(_ change: (inout NoteProfile) -> Void) {
        guard let index = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        change(&profiles[index])
    }

    private static func palette(for image: NSImage, brightness: Double, overlay: Double) -> [NSColor] {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 24,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return [.white] }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: 24, height: 24),
                   from: .zero, operation: .copy, fraction: 1)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        struct Bucket { var count = 0; var red = 0.0; var green = 0.0; var blue = 0.0 }
        var buckets: [Int: Bucket] = [:]
        for y in 0..<24 {
            for x in 0..<24 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.alphaComponent > 0.1 else { continue }
                let r = Double(color.redComponent), g = Double(color.greenComponent), b = Double(color.blueComponent)
                let key = Int(r * 3) * 16 + Int(g * 3) * 4 + Int(b * 3)
                var bucket = buckets[key] ?? Bucket()
                bucket.count += 1; bucket.red += r; bucket.green += g; bucket.blue += b
                buckets[key] = bucket
            }
        }
        guard let dominant = buckets.values.max(by: { $0.count < $1.count }), dominant.count > 0 else {
            return [.white]
        }
        let shade = max(0, 1 - overlay)
        let r = min(1, dominant.red / Double(dominant.count) * brightness) * shade
        let g = min(1, dominant.green / Double(dominant.count) * brightness) * shade
        let b = min(1, dominant.blue / Double(dominant.count) * brightness) * shade
        let background = NSColor(deviceRed: r, green: g, blue: b, alpha: 1)
        return coordinatedTextColors(for: background)
    }

    private static func coordinatedTextColors(for backgroundColor: NSColor) -> [NSColor] {
        let background = backgroundColor.usingColorSpace(.deviceRGB) ?? backgroundColor
        let r = Double(background.redComponent)
        let g = Double(background.greenComponent)
        let b = Double(background.blueComponent)
        var hue: CGFloat = 0, saturation: CGFloat = 0, value: CGFloat = 0, alpha: CGFloat = 0
        background.getHue(&hue, saturation: &saturation, brightness: &value, alpha: &alpha)
        let luminance = relativeLuminance(r: r, g: g, b: b)
        let lightText = luminance < 0.40
        let values: [CGFloat] = lightText ? [0.99, 0.94, 0.88, 0.92] : [0.04, 0.10, 0.16, 0.12]
        let hues: [CGFloat] = [hue, hue + 0.06, hue - 0.08, hue + 0.5]
        let saturations: [CGFloat] = [0.03, min(0.22, saturation * 0.45),
                                     min(0.30, saturation * 0.6), min(0.18, saturation * 0.35)]
        var result: [NSColor] = []
        for index in 0..<4 {
            let wrappedHue = hues[index] - floor(hues[index])
            let candidate = NSColor(deviceHue: wrappedHue, saturation: saturations[index],
                                    brightness: values[index], alpha: 1)
            if contrast(candidate, background) >= 4.5 { result.append(candidate) }
        }
        let fallback: NSColor = lightText ? .white : .black
        while result.count < 4 { result.append(fallback.withAlphaComponent(1)) }
        return result
    }

    private static func contrast(_ first: NSColor, _ second: NSColor) -> Double {
        func luminance(_ color: NSColor) -> Double {
            let rgb = color.usingColorSpace(.deviceRGB) ?? color
            return relativeLuminance(r: Double(rgb.redComponent), g: Double(rgb.greenComponent),
                                     b: Double(rgb.blueComponent))
        }
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    func addProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = Self.makeEmptyProfile(
            named: name.isEmpty ? "新便签 \(profiles.count)" : name
        )
        profiles.append(profile)
        newProfileName = ""
        switchProfile(to: profile.id)
    }

    func selectProfile(_ id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        switchProfile(to: id)
    }

    func setDefaultProfile(_ id: UUID) {
        guard id != defaultProfileID, profiles.contains(where: { $0.id == id }) else { return }
        defaultProfileID = id
        if enabledRule(for: lastActivatedBundleID)?.profileID == nil {
            switchProfile(to: id)
        }
    }

    func canDeleteProfile(_ id: UUID) -> Bool {
        id != defaultProfileID && !rules.contains(where: { $0.profileID == id })
    }

    func deleteProfile(_ id: UUID) {
        guard canDeleteProfile(id), let profile = profiles.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "删除“\(profile.name)”？"
        alert.informativeText = "此便签的文字和背景会被删除。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard runSystemModal({ alert.runModal() }) == .alertFirstButtonReturn else { return }
        flushText()
        if activeProfileID == id {
            activeProfileID = defaultProfileID
        }
        profiles.removeAll { $0.id == id }
    }

    private func switchProfile(to id: UUID) {
        flushText()
        clearTransientTaskUndo?()
        guard activeProfileID != id else { return }
        // A decoded full-resolution background can occupy tens of megabytes.
        // Keep only the current profile's image in memory; its original data
        // remains stored on the profile and will be decoded again when needed.
        imageCache.removeAll(keepingCapacity: true)
        activeProfileID = id
        if let panelWindow { updateBackgroundDecodeLimit(for: panelWindow) }
    }

    func updateBackgroundDecodeLimit(for window: NSWindow) {
        let longestSide = max(window.frame.width, window.frame.height)
        let requiredPixels = longestSide * window.backingScaleFactor * max(1, imageZoom)
        let nextLimit: Int
        if requiredPixels <= 1200 {
            nextLimit = 1536
        } else if requiredPixels <= 2400 {
            nextLimit = 3072
        } else {
            nextLimit = .max
        }
        guard nextLimit != backgroundDecodePixelLimit else { return }
        backgroundDecodePixelLimit = nextLimit
        imageCache.removeAll(keepingCapacity: true)
    }

    private static func displayImage(from data: Data, maxPixelSize: Int) -> NSImage? {
        guard maxPixelSize != .max,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return NSImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return NSImage(data: data) }
        return NSImage(cgImage: thumbnail,
                       size: NSSize(width: thumbnail.width, height: thumbnail.height))
    }

    func renameProfile(_ id: UUID, to name: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[index].name = name
    }

    func addAppRule() -> UUID? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.message = "选择要设置显示规则的 App"
        guard runSystemModal({ panel.runModal() }) == .OK, let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
        let name = FileManager.default.displayName(atPath: url.path)
            .replacingOccurrences(of: ".app", with: "")
        var rule = rules.first { $0.bundleIdentifier == bundleID } ??
            AppRule(id: UUID(), bundleIdentifier: bundleID, appName: name,
                    appPath: url.path, profileID: nil, enabled: true, source: .manual)
        rule.appName = name
        rule.appPath = url.path
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            rules.append(rule)
        }
        if suggestion?.bundleIdentifier == bundleID { suggestion = nil }
        return rule.id
    }

    func updateRule(_ id: UUID, change: (inout AppRule) -> Void) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        var rule = rules[index]
        let oldProfile = rule.enabled ? rule.profileID : nil
        change(&rule)
        if let id = rule.profileID, !profiles.contains(where: { $0.id == id }) { return }
        rule.source = .manual
        rules[index] = rule
        if lastActivatedBundleID == rule.bundleIdentifier {
            let newProfile = rule.enabled ? rule.profileID : nil
            if oldProfile != newProfile { switchProfile(to: newProfile ?? defaultProfileID) }
            windowBehaviorChanged?()
        }
    }

    private func enabledRule(for bundleID: String?) -> AppRule? {
        rules.first { $0.enabled && $0.bundleIdentifier == bundleID }
    }

    func displayModes(for bundleID: String?) -> DisplayModes {
        displaySettings.modes(for: enabledRule(for: bundleID))
    }

    func setEdgeDockSide(_ side: EdgeDockSide?) {
        guard edgeDockSide != side else { return }
        edgeDockSide = side
        if side != nil {
            isHovering = false
            showingAppearance = false
            showingSettings = false
        }
    }

    func deleteRule(_ id: UUID) {
        guard let rule = rules.first(where: { $0.id == id }) else { return }
        rules.removeAll { $0.id == id }
        if rule.bundleIdentifier == lastActivatedBundleID {
            if rule.enabled && rule.profileID != nil { switchProfile(to: defaultProfileID) }
            windowBehaviorChanged?()
        }
    }

    func handleActivatedApp(_ app: NSRunningApplication?) {
        let bundleID = app?.bundleIdentifier
        if let bundleID, bundleID == Bundle.main.bundleIdentifier { return }
        lastActivatedBundleID = bundleID
        suggestionTask?.cancel()
        suggestion = nil
        let targetID = enabledRule(for: bundleID)?.profileID ?? defaultProfileID
        if targetID != activeProfileID { switchProfile(to: targetID) }
        guard let bundleID else { return }
        let existingRule = rules.first { $0.bundleIdentifier == bundleID }
        guard existingRule == nil, suggestionsEnabled,
              bundleID != "com.apple.finder",
              !ignoredSuggestionIDs.contains(bundleID),
              !snoozedSuggestionIDs.contains(bundleID) else { return }
        let candidate = AppSuggestion(bundleIdentifier: bundleID,
            appName: app?.localizedName ?? bundleID,
            appPath: app?.bundleURL?.path ?? "")
        suggestionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled,
                  self?.lastActivatedBundleID == bundleID,
                  self?.rules.contains(where: { $0.bundleIdentifier == bundleID }) == false else { return }
            self?.suggestion = candidate
        }
    }

    func createSuggestedAssociation() {
        guard let suggestion else { return }
        guard !rules.contains(where: { $0.bundleIdentifier == suggestion.bundleIdentifier }) else {
            self.suggestion = nil
            return
        }
        let profile = Self.makeEmptyProfile(named: "\(suggestion.appName) 便签")
        profiles.append(profile)
        rules.append(AppRule(id: UUID(), bundleIdentifier: suggestion.bundleIdentifier,
                             appName: suggestion.appName, appPath: suggestion.appPath,
                             profileID: profile.id, enabled: true, source: .suggested))
        switchProfile(to: profile.id)
        self.suggestion = nil
        windowBehaviorChanged?()
    }

    func snoozeSuggestion() {
        if let suggestion { snoozedSuggestionIDs.insert(suggestion.bundleIdentifier) }
        suggestion = nil
    }

    func neverSuggestCurrentApp() {
        if let suggestion {
            ignoredSuggestionIDs.insert(suggestion.bundleIdentifier)
            defaults.set(Array(ignoredSuggestionIDs), forKey: Keys.ignoredSuggestionIDs)
        }
        suggestion = nil
    }

    private func persistDisplaySettings() {
        if let data = try? JSONEncoder().encode(displaySettings) {
            defaults.set(data, forKey: Keys.displaySettings)
        }
    }

    func save(frame: NSRect) { defaults.set(NSStringFromRect(frame), forKey: Keys.windowFrame) }

    func restoredFrame() -> NSRect? {
        guard let value = defaults.string(forKey: Keys.windowFrame) else { return nil }
        return Self.validatedFrame(value)
    }

    private static func validatedFrame(_ value: String) -> NSRect? {
        let frame = NSRectFromString(value)
        guard frame.width.isFinite, frame.height.isFinite,
              frame.width >= 220, frame.height >= 180 else { return nil }
        guard let screen = NSScreen.screens.first(where: { screen in
            let visiblePart = screen.visibleFrame.intersection(frame)
            return !visiblePart.isNull && visiblePart.width >= 80 && visiblePart.height >= 60
        }) else { return nil }
        let bounds = screen.visibleFrame
        guard frame.width < bounds.width - 20, frame.height < bounds.height - 20 else { return nil }
        return frame
    }

    func exportBackup() {
        flushText()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "情境便签备份-\(Self.backupDateString()).json"
        panel.message = "备份包含所有便签文字、背景、App 关联与常用设置。"
        guard runSystemModal({ panel.runModal() }) == .OK, let url = panel.url else { return }

        do {
            let preferences = BackupPreferences(
                displaySettings: displaySettings,
                defaultProfileID: defaultProfileID,
                showOnAllSpaces: showOnAllSpaces,
                showStatusItem: showStatusItem,
                suggestionsEnabled: suggestionsEnabled,
                completionBehavior: completionBehavior.rawValue,
                ignoredSuggestionIDs: Array(ignoredSuggestionIDs),
                windowFrame: panelWindow.map { NSStringFromRect($0.frame) }
                    ?? defaults.string(forKey: Keys.windowFrame),
                dailyReminderEnabled: dailyReminderEnabled,
                dailyReminderMinuteOfDay: dailyReminderMinuteOfDay
            )
            let backup = NoteBackup(formatVersion: 2, exportedAt: Date(),
                                    profiles: profiles, rules: rules,
                                    preferences: preferences)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(backup).write(to: url, options: .atomic)
        } catch {
            showBackupAlert(title: "无法导出备份", message: error.localizedDescription)
        }
    }

    func restoreBackup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "选择由情境便签导出的备份文件。"
        guard runSystemModal({ panel.runModal() }) == .OK, let url = panel.url else { return }

        let backup: NoteBackup
        do {
            backup = try JSONDecoder().decode(NoteBackup.self, from: Data(contentsOf: url))
        } catch {
            showBackupAlert(title: "无法读取备份", message: "文件不是有效的情境便签备份。")
            return
        }

        let profileIDs = Set(backup.profiles.map(\.id))
        guard (1...2).contains(backup.formatVersion), !backup.profiles.isEmpty,
              profileIDs.count == backup.profiles.count,
              backup.preferences?.defaultProfileID.map(profileIDs.contains) ?? true,
              backup.formatVersion == 1 || backup.preferences?.displaySettings != nil,
              backup.formatVersion == 2 || backup.rules.allSatisfy({ $0.profileID != nil }),
              Self.validRules(backup.rules, profileIDs: profileIDs) else {
            showBackupAlert(title: "无法读取备份", message: "备份内容不完整或版本不受支持。")
            return
        }

        let confirmation = NSAlert()
        confirmation.messageText = "恢复这个备份？"
        confirmation.informativeText = "当前便签、App 关联和备份中包含的常用设置会被替换。恢复前会自动保留当前便签数据作为内部回退。"
        confirmation.addButton(withTitle: "恢复")
        confirmation.addButton(withTitle: "取消")
        guard runSystemModal({ confirmation.runModal() }) == .alertFirstButtonReturn else { return }

        flushText()
        textPersistenceTask?.cancel()
        textPersistenceTask = nil
        suggestionTask?.cancel()
        suggestion = nil
        imageCache.removeAll()
        defaultProfileID = backup.preferences?.defaultProfileID ?? backup.profiles[0].id
        activeProfileID = defaultProfileID
        profiles = backup.profiles
        let oldDocking = backup.preferences?.dockAssociatedApps ?? true
        rules = backup.rules.map { saved in
            var rule = saved
            rule.migrateFullscreen(docking: oldDocking)
            return rule
        }
        activeProfileID = enabledRule(for: lastActivatedBundleID)?.profileID ?? defaultProfileID
        if let preferences = backup.preferences {
            displaySettings = preferences.displaySettings ??
                .legacy(pinned: preferences.alwaysOnTop ?? true, docked: oldDocking,
                        showInFullscreen: preferences.defaultShowInFullscreen ?? true)
            showOnAllSpaces = preferences.showOnAllSpaces
            showStatusItem = preferences.showStatusItem
            suggestionsEnabled = preferences.suggestionsEnabled
            completionBehavior = CompletionBehavior(rawValue: preferences.completionBehavior)
                ?? .strikethrough
            ignoredSuggestionIDs = Set(preferences.ignoredSuggestionIDs)
            defaults.set(Array(ignoredSuggestionIDs), forKey: Keys.ignoredSuggestionIDs)
            if let reminderMinute = preferences.dailyReminderMinuteOfDay {
                dailyReminderMinuteOfDay = min(max(reminderMinute, 0), 23 * 60 + 59)
            }
            if let reminderEnabled = preferences.dailyReminderEnabled {
                dailyReminderEnabled = reminderEnabled
            }
            if let value = preferences.windowFrame,
               let frame = Self.validatedFrame(value) {
                defaults.set(value, forKey: Keys.windowFrame)
                panelWindow?.setFrame(frame, display: true)
            }
        }
        windowBehaviorChanged?()
        showBackupAlert(title: "备份已恢复", message: "已恢复 \(profiles.count) 个便签。")
    }

    private static func backupDateString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private static func decodeProfiles(from data: Data) -> [NoteProfile]? {
        guard let profiles = try? JSONDecoder().decode([NoteProfile].self, from: data),
              !profiles.isEmpty,
              Set(profiles.map(\.id)).count == profiles.count else { return nil }
        return profiles
    }

    private static func decodeRules(from data: Data,
                                    validProfileIDs: Set<UUID>) -> [AppRule]? {
        guard let rules = try? JSONDecoder().decode([AppRule].self, from: data),
              validRules(rules, profileIDs: validProfileIDs)
        else { return nil }
        return rules
    }

    private static func validRules(_ rules: [AppRule], profileIDs: Set<UUID>) -> Bool {
        Set(rules.map(\.id)).count == rules.count &&
        Set(rules.map(\.bundleIdentifier)).count == rules.count &&
        rules.allSatisfy { !$0.bundleIdentifier.isEmpty && ($0.profileID.map(profileIDs.contains) ?? true) }
    }

    private static func makeEmptyProfile(named name: String) -> NoteProfile {
        NoteProfile(id: UUID(), name: name, text: "", imageData: nil, imageOpacity: 0.65)
    }

    private func showBackupAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        _ = runSystemModal { alert.runModal() }
    }

    func chooseBackground() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if runSystemModal({ panel.runModal() }) == .OK, let url = panel.url,
           let data = try? Data(contentsOf: url) {
            imageCache.removeValue(forKey: activeProfileID)
            updateActive { $0.imageData = data; $0.appearanceMode = .image }
        }
    }

    private func runSystemModal<T>(_ action: () -> T) -> T {
        let previousLevel = panelWindow?.level
        panelWindow?.level = .floating
        defer {
            if let previousLevel { panelWindow?.level = previousLevel }
        }
        return action()
    }

    private func persistProfiles() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        if let previous = defaults.data(forKey: Keys.profiles), previous != data {
            defaults.set(previous, forKey: Keys.profilesBackup)
        }
        defaults.set(data, forKey: Keys.profiles)
    }

    private func persistRules() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        if let previous = defaults.data(forKey: Keys.appRules), previous != data {
            defaults.set(previous, forKey: Keys.appRulesBackup)
        }
        defaults.set(data, forKey: Keys.appRules)
    }
}
