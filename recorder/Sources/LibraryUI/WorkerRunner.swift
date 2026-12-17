import Foundation
import RecorderCore

public struct WorkerResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stderrTail: String

    /// `meetworker` exits 75 (EX_TEMPFAIL) when another worker run holds the lock.
    public var isBusy: Bool { exitCode == 75 }
}

public protocol WorkerRunning: Sendable {
    func run(_ arguments: [String]) async -> WorkerResult
    /// `input` goes to the worker's stdin (e.g. a secret that must not appear in a process list).
    func run(_ arguments: [String], input: String?) async -> WorkerResult
}

extension WorkerRunning {
    public func run(_ arguments: [String], input: String?) async -> WorkerResult { await run(arguments) }
}

/// Runs `uv run --project <worker> meetworker …`. Apps launched from Finder get a minimal PATH, and
/// `lark-cli`/`gws` are Node scripts (`#!/usr/bin/env node`), so PATH is set explicitly.
public struct UVWorkerRunner: WorkerRunning {
    /// Every worker call the window makes, so "I clicked and nothing happened" can be diagnosed.
    public static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MeetRecorder/app.log")

    static func log(_ arguments: [String], exitCode: Int32, stderrTail: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) meetworker \(arguments.joined(separator: " ")) → exit \(exitCode)"
            + (stderrTail.isEmpty ? "" : "\n    " + stderrTail.replacingOccurrences(of: "\n", with: "\n    ")) + "\n"
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: logURL)
        }
    }

    public let uv: URL
    public let project: URL
    /// Where uv keeps the virtualenv (nil = inside the project, fine for a source checkout).
    public let environment: URL?

    public init(uv: URL, project: URL, environment: URL? = nil) {
        self.uv = uv
        self.project = project
        self.environment = environment
    }

    public func run(_ arguments: [String]) async -> WorkerResult { await run(arguments, input: nil) }

    public func run(_ arguments: [String], input: String?) async -> WorkerResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = uv
                process.arguments = ["run", "--quiet", "--project", project.path, "meetworker"] + arguments
                var env = ProcessInfo.processInfo.environment
                let basePath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                if let helpers = AppDefaults.bundledHelpersDir {
                    env["PATH"] = "\(helpers.path):\(basePath)"
                    env["MEETREC_HELPERS_DIR"] = helpers.path
                } else {
                    env["PATH"] = basePath
                }
                if let environment { env["UV_PROJECT_ENVIRONMENT"] = environment.path }
                env["MEETREC_EDITION"] = AppDefaults.edition.rawValue
                env["MEETREC_LANG"] = AppLanguage.current
                process.environment = env
                let stderr = Pipe()
                process.standardError = stderr
                process.standardOutput = FileHandle.nullDevice
                let stdin = Pipe()
                if input != nil { process.standardInput = stdin }
                do {
                    try process.run()
                    if let input {
                        stdin.fileHandleForWriting.write(Data(input.utf8))
                        try? stdin.fileHandleForWriting.close()
                    }
                } catch {
                    Self.log(arguments, exitCode: -1, stderrTail: "\(error)")
                    continuation.resume(returning: WorkerResult(exitCode: -1, stderrTail: "\(error)"))
                    return
                }
                let data = stderr.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let tail = String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(20).joined(separator: "\n")
                Self.log(arguments, exitCode: process.terminationStatus, stderrTail: tail)
                continuation.resume(returning: WorkerResult(exitCode: process.terminationStatus, stderrTail: tail))
            }
        }
    }
}
