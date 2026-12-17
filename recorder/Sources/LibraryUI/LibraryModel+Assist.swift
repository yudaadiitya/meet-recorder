import Foundation
import RecorderCore

public struct AskSource: Identifiable, Equatable, Sendable {
    public var id: String { meetingID }
    public let meetingID: String
    public let title: String
    public let date: String
    public let note: String
}

public struct AskReply: Equatable, Sendable {
    public let answer: String
    public let sources: [AskSource]
}

/// A follow-up message drafted for one action item. Never sent from here: the user copies it.
public struct FollowUpDraft: Equatable, Sendable {
    public let itemID: String          // BoardItem.id
    public let owner: String
    public var text: String
    public var busy: Bool
    public var error: String?
}

extension LibraryModel {
    /// Ask the summary engine about the library (through the worker, which masks sensitive data and leaves private
    /// meetings and off-the-record lines out).
    public func ask(_ question: String, days: Int = 60) async {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !asking else { return }
        asked = question
        askReply = nil
        askError = nil
        asking = true
        defer { asking = false }
        let (result, json) = await runAssist(["ask", "--question", question, "--days", String(days)])
        if let json, json["ok"] as? Bool == true, let answer = json["answer"] as? String {
            let sources = (json["sources"] as? [[String: Any]] ?? []).compactMap { entry -> AskSource? in
                guard let id = entry["meeting_id"] as? String else { return nil }
                return AskSource(meetingID: id, title: entry["title"] as? String ?? id, date: entry["date"] as? String ?? "",
                                 note: entry["note"] as? String ?? "")
            }
            askReply = AskReply(answer: answer, sources: sources)
        } else {
            askError = Self.assistError(json, result)
        }
    }

    public func clearAsk() {
        asked = nil
        askReply = nil
        askError = nil
    }

    /// Draft (or redraft in other words) a follow-up for one open action item.
    public func draftFollowUp(for entry: BoardItem, again: Bool = false) async {
        let previous = again ? (draft?.text ?? "") : ""
        draft = FollowUpDraft(itemID: entry.id, owner: Self.namedOwner(entry), text: previous, busy: true, error: nil)
        var args = ["draft-followup", entry.meetingDir.path, "--item", entry.item.id]
        if !previous.isEmpty { args += ["--previous", previous] }
        let (result, json) = await runAssist(args)
        guard draft?.itemID == entry.id else { return }   // the user moved to another item meanwhile
        if let json, json["ok"] as? Bool == true, let message = json["message"] as? String {
            draft = FollowUpDraft(itemID: entry.id, owner: Self.namedOwner(entry),
                                  text: message, busy: false, error: nil)
        } else {
            draft = FollowUpDraft(itemID: entry.id, owner: Self.namedOwner(entry), text: previous, busy: false,
                                  error: Self.assistError(json, result))
        }
    }

    public func closeDraft() { draft = nil }

    /// The person named in the meeting; empty when nobody was named.
    static func namedOwner(_ entry: BoardItem) -> String {
        (entry.item.mentionedOwner ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// The worker writes its answer to a file (its stdout is not captured).
    private func runAssist(_ arguments: [String]) async -> (WorkerResult, [String: Any]?) {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-assist-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let result = await worker.run(arguments + ["--out", out.path])
        let json = (try? Data(contentsOf: out)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (result, json)
    }

    static func assistError(_ json: [String: Any]?, _ result: WorkerResult) -> String {
        if json?["status"] as? String == "auth_expired" {
            return L("Login mesin ringkasan kedaluwarsa. Buka Pengaturan › Koneksi.")
        }
        let detail = (json?["error"] as? String) ?? result.stderrTail
        return detail.isEmpty ? L("Gagal. Coba lagi sebentar lagi.") : String(detail.suffix(240))
    }

    /// Snapshots only: a sample answer / draft so the screens can be checked without calling the engine.
    public func previewAnswer() {
        asked = "Apa yang diputuskan soal rilis minggu ini?"
        askReply = AskReply(answer: "Rilis dijadwalkan Kamis, setelah Dimas menyiapkan server staging. Sari mengirim desain onboarding hari Jumat.",
                            sources: [AskSource(meetingID: "x", title: "Sprint Review", date: "2026-10-19", note: "")])
    }

    public func previewDraft(busy: Bool) {
        guard let entry = Attention.grouped(boardItems).values.flatMap({ $0 }).first else { return }
        draft = FollowUpDraft(itemID: entry.id, owner: Self.namedOwner(entry),
                              text: busy ? "" : "Hai, dari meeting kemarin: apakah ini sudah aman sebelum tenggatnya? Kabari kalau ada yang perlu dibantu.",
                              busy: busy, error: nil)
    }
}
