import Foundation

public struct SetupAction: Decodable, Equatable, Sendable {
    public enum Kind: String, Decodable, Sendable { case terminal, worker, profile }
    public var kind: Kind
    public var label: String
    public var command: String?
    public var workerArgs: [String]?

    enum CodingKeys: String, CodingKey {
        case kind, label, command
        case workerArgs = "worker_args"
    }

    public init(kind: Kind, label: String, command: String?, workerArgs: [String]?) {
        self.kind = kind
        self.label = label
        self.command = command
        self.workerArgs = workerArgs
    }
}

public struct SetupItem: Decodable, Equatable, Sendable, Identifiable {
    public var id: String
    public var group: String
    public var name: String
    public var purpose: String
    public var state: String
    public var required: Bool
    public var detail: String
    public var action: SetupAction?

    public var isOK: Bool { state == "ok" }

    public init(id: String, group: String, name: String, purpose: String, state: String, required: Bool,
                detail: String, action: SetupAction?) {
        self.id = id
        self.group = group
        self.name = name
        self.purpose = purpose
        self.state = state
        self.required = required
        self.detail = detail
        self.action = action
    }
}

/// `~/Library/Application Support/MeetRecorder/setup.json`, written by `meetworker setup-status`.
public struct SetupReport: Decodable, Equatable, Sendable {
    public var schema: String
    public var ready: Bool
    public var items: [SetupItem]

    public static func load(from stateDir: URL) -> SetupReport? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("setup.json")),
              let report = try? JSONDecoder().decode(SetupReport.self, from: data), report.schema == "meetrec.setup.v1"
        else { return nil }
        return report
    }

    public init(schema: String = "meetrec.setup.v1", ready: Bool, items: [SetupItem]) {
        self.schema = schema
        self.ready = ready
        self.items = items
    }

    /// Without uv the worker (which writes setup.json) cannot run at all, so the app shows this one step itself.
    /// With Homebrew it installs uv the usual way; otherwise uv's own installer, which needs no password and
    /// leaves the shell profile alone (the app and worker look in ~/.local/bin).
    public static func uvMissing(brew: String?) -> SetupReport {
        let command = brew.map { "\($0) install uv" }
            ?? "curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh"
        return SetupReport(ready: false, items: [
            SetupItem(id: "uv", group: "alat", name: L("uv (penjalan Python)"),
                      purpose: L("Menjalankan pemroses rekaman. Pasang ini dulu, lalu tekan Cek ulang."),
                      state: "missing", required: true, detail: L("Belum terpasang"),
                      action: SetupAction(kind: .terminal, label: L("Pasang"), command: command, workerArgs: nil)),
        ])
    }

    /// Required items that are not in place: the app cannot work until these are done.
    public var blocking: [SetupItem] { items.filter { $0.required && !$0.isOK } }

    /// Items by group, groups in the order they first appear.
    public var groups: [(String, [SetupItem])] {
        var order: [String] = []
        for item in items where !order.contains(item.group) { order.append(item.group) }
        return order.map { group in (group, items.filter { $0.group == group }) }
    }
}

/// `models-progress.json`, polled while `meetworker models-download` runs.
public struct ModelProgress: Decodable, Equatable, Sendable {
    public enum State: String, Decodable, Sendable { case downloading, done, error }
    public var model: String
    public var name: String
    public var state: State
    public var done: Int64?
    public var total: Int64?
    public var error: String?

    public var fraction: Double {
        switch state {
        case .done: return 1
        case .error: return 0
        case .downloading:
            guard let done, let total, total > 0 else { return 0 }
            return min(1, Double(done) / Double(total))
        }
    }

    public static func load(from stateDir: URL) -> ModelProgress? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("models-progress.json")) else { return nil }
        return try? JSONDecoder().decode(ModelProgress.self, from: data)
    }
}

/// Opens Terminal on a small script (installs, logins): the user watches it and types any password there.
public enum TerminalScript {
    public static func write(id: String, title: String, command: String, in dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id).command")
        let body = """
        #!/bin/bash
        export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
        echo "MeetRecorder — \(title)"
        echo
        \(command)
        echo
        read -r -p L("Selesai — tekan Enter untuk menutup. ") _
        """
        try Data((body + "\n").utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
