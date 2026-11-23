import Darwin
import Foundation

enum DailyReminderLauncher {
    private static let label = "local.contextnote.mvp.daily-reminder"
    private static let plistName = "\(label).plist"

    static func update(enabled: Bool, minuteOfDay: Int) -> String? {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return nil }

        let fileManager = FileManager.default
        let launchAgentsDirectory = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let plistURL = launchAgentsDirectory.appendingPathComponent(plistName)
        let domain = "gui/\(getuid())"

        guard enabled else {
            _ = runLaunchctl(["bootout", domain, plistURL.path])
            try? fileManager.removeItem(at: plistURL)
            return nil
        }

        let helperURL = bundleURL
            .appendingPathComponent("Contents/Helpers/ContextNoteReminderAgent")
        guard fileManager.isExecutableFile(atPath: helperURL.path) else {
            return "定时启动器暂时不可用"
        }

        let clampedMinute = min(max(minuteOfDay, 0), 23 * 60 + 59)
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [
                helperURL.path,
                String(clampedMinute),
                bundleURL.path
            ],
            "RunAtLoad": true,
            "StartCalendarInterval": [
                "Hour": clampedMinute / 60,
                "Minute": clampedMinute % 60
            ],
            "ProcessType": "Background",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null"
        ]

        do {
            let data = try PropertyListSerialization.data(
                fromPropertyList: plist,
                format: .xml,
                options: 0
            )
            try fileManager.createDirectory(at: launchAgentsDirectory,
                                            withIntermediateDirectories: true)

            if (try? Data(contentsOf: plistURL)) == data,
               runLaunchctl(["print", "\(domain)/\(label)"]) == 0 {
                return "已启用错过时间后的自动启动"
            }

            _ = runLaunchctl(["bootout", domain, plistURL.path])
            try data.write(to: plistURL, options: .atomic)
            guard runLaunchctl(["bootstrap", domain, plistURL.path]) == 0 else {
                return "无法启用错过时间后的自动启动"
            }
            return "已启用错过时间后的自动启动"
        } catch {
            return "无法启用错过时间后的自动启动"
        }
    }

    @discardableResult
    private static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
