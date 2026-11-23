import Foundation

guard CommandLine.arguments.count >= 3,
      let reminderMinute = Int(CommandLine.arguments[1]) else {
    exit(0)
}

let components = Calendar.current.dateComponents([.hour, .minute], from: Date())
guard let hour = components.hour, let minute = components.minute,
      hour * 60 + minute >= reminderMinute else {
    exit(0)
}

let appPath = CommandLine.arguments[2]
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
process.arguments = ["-g", appPath]
process.standardOutput = FileHandle.nullDevice
process.standardError = FileHandle.nullDevice

do {
    try process.run()
    process.waitUntilExit()
} catch {
    exit(0)
}
