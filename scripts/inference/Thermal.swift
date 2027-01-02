import Foundation

// Sample only the OS pressure classification for the duration of a child trial.
let arguments = Array(CommandLine.arguments.dropFirst())
guard let executable = arguments.first else { exit(64) }
let task = Process()
task.executableURL = URL(fileURLWithPath: executable)
task.arguments = Array(arguments.dropFirst())
task.standardOutput = FileHandle.standardError
let start = ProcessInfo.processInfo.systemUptime
try task.run()
var samples = [[String: Any]]()
repeat {
    let info = ProcessInfo.processInfo
    let level: String
    switch info.thermalState {
    case .nominal: level = "nominal"
    case .fair: level = "fair"
    case .serious: level = "serious"
    case .critical: level = "critical"
    @unknown default: level = "unknown"
    }
    samples.append(["seconds": info.systemUptime - start, "thermal": level,
                    "lowPowerMode": info.isLowPowerModeEnabled])
    Thread.sleep(forTimeInterval: 1)
} while task.isRunning
task.waitUntilExit()
let data = try JSONSerialization.data(withJSONObject: samples, options: [.sortedKeys, .prettyPrinted])
print(String(decoding: data, as: UTF8.self))
exit(task.terminationStatus)
