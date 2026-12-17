import AudioCapture
import Foundation
import RecorderCore

// Spike tool. Run from your own Terminal (TCC prompts are attributed to the terminal app).
//   meetrec-probe list [seconds]                 — print audio processes each second
//   meetrec-probe record <seconds> <dir> [--vp]  — record system.caf + mic.caf

let matcher = AppDefaults.matcher
let args = Array(CommandLine.arguments.dropFirst())

func printSnapshot() throws {
    let rows = try CoreAudioProcessList.snapshot().filter { $0.isRunningInput || $0.isRunningOutput || matcher.matches($0) }
    print("--- \(Date())")
    for p in rows {
        let flags = (p.isRunningInput ? "IN " : "   ") + (p.isRunningOutput ? "OUT" : "   ")
        let mark = matcher.matches(p) ? "*" : " "
        print("\(mark) obj=\(p.objectID) pid=\(p.pid) \(flags) \(p.bundleID.isEmpty ? "<no bundle>" : p.bundleID)  \(p.executablePath)")
    }
}

switch args.first {
case "list":
    let seconds = Int(args.dropFirst().first ?? "1") ?? 1
    for i in 0..<seconds {
        try printSnapshot()
        if i < seconds - 1 { Thread.sleep(forTimeInterval: 1) }
    }
case "record":
    guard args.count >= 3, let seconds = Double(args[1]) else {
        print("usage: meetrec-probe record <seconds> <dir> [--vp]"); exit(2)
    }
    let dir = URL(fileURLWithPath: args[2], isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let capture = DualTrackCapture(matcher: matcher, ownPID: getpid(), voiceProcessing: args.contains("--vp"))
    try capture.start(sessionDir: dir)
    print("Recording \(Int(seconds))s into \(dir.path) …")
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        capture.refreshTargets((try? CoreAudioProcessList.snapshot()) ?? [])
    }
    capture.stop()
    print("Done.")
default:
    print("usage: meetrec-probe list [seconds] | record <seconds> <dir> [--vp]")
    exit(2)
}
