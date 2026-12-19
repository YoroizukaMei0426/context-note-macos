import AppKit

enum NoteDisplayMode: String, Codable, CaseIterable {
    case floating, pinned, docked, hidden

    var title: String {
        switch self {
        case .floating: "普通悬浮"
        case .pinned: "保持置顶"
        case .docked: "边缘吸附"
        case .hidden: "隐藏"
        }
    }
}

enum FullscreenDisplayMode: String, Codable, CaseIterable {
    case visible, docked, hidden

    var title: String {
        switch self {
        case .visible: "完整显示"
        case .docked: "边缘吸附"
        case .hidden: "隐藏"
        }
    }

    var windowMode: NoteDisplayMode {
        switch self {
        case .visible: .pinned
        case .docked: .docked
        case .hidden: .hidden
        }
    }
}

struct DisplayModes: Codable, Equatable {
    var normal: NoteDisplayMode
    var fullscreen: FullscreenDisplayMode
}

struct DisplaySettings: Codable, Equatable {
    var linked = DisplayModes(normal: .docked, fullscreen: .docked)
    var unlinked = DisplayModes(normal: .floating, fullscreen: .hidden)

    static func legacy(pinned: Bool, docked: Bool, showInFullscreen: Bool) -> Self {
        let regular: NoteDisplayMode = pinned ? .pinned : .floating
        return Self(linked: DisplayModes(normal: docked ? .docked : regular,
                                         fullscreen: docked ? .docked : .visible),
                    unlinked: DisplayModes(normal: regular,
                                           fullscreen: showInFullscreen ? .visible : .hidden))
    }

    func modes(for rule: AppRule?) -> DisplayModes {
        guard let rule, rule.enabled else { return unlinked }
        let group = rule.profileID == nil ? unlinked : linked
        return DisplayModes(normal: rule.normalMode ?? group.normal,
                            fullscreen: rule.fullscreenMode ?? group.fullscreen)
    }
}

struct NoteWindowPolicy: Equatable {
    let isFullscreen: Bool
    let mode: NoteDisplayMode
    let showOnAllSpaces: Bool

    var isHidden: Bool { mode == .hidden }
    var usesDock: Bool { mode == .docked }

    var level: NSWindow.Level {
        if isHidden { return .normal }
        if isFullscreen { return .screenSaver }
        return mode == .pinned || usesDock ? .floating : .normal
    }

    var collectionBehavior: NSWindow.CollectionBehavior {
        var behavior: NSWindow.CollectionBehavior = [.stationary]
        if isFullscreen && !isHidden {
            // Include the active full-screen Space for the duration of that context.
            behavior.formUnion([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary])
        } else {
            behavior.insert(.fullScreenNone)
            if usesDock || showOnAllSpaces { behavior.insert(.canJoinAllSpaces) }
        }
        return behavior
    }
}
