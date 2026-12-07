import AppKit

struct NoteWindowPolicy: Equatable {
    let isFullscreen: Bool
    let allowsFullscreen: Bool
    let showOnAllSpaces: Bool
    let alwaysOnTop: Bool
    let dockingEnabled: Bool
    let hasDockTarget: Bool

    var hidesInFullscreen: Bool { isFullscreen && !allowsFullscreen }
    var usesDock: Bool { dockingEnabled && hasDockTarget && !hidesInFullscreen }

    var level: NSWindow.Level {
        if hidesInFullscreen { return .normal }
        if isFullscreen { return .screenSaver }
        return alwaysOnTop || usesDock ? .floating : .normal
    }

    var collectionBehavior: NSWindow.CollectionBehavior {
        var behavior: NSWindow.CollectionBehavior = [.stationary]
        if isFullscreen && allowsFullscreen {
            // Include the active full-screen Space for the duration of that context.
            behavior.formUnion([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary])
        } else {
            behavior.insert(.fullScreenNone)
            if showOnAllSpaces { behavior.insert(.canJoinAllSpaces) }
        }
        return behavior
    }
}
