import Foundation
import RecorderCore

/// One name suggested by voice for one or more labels of a meeting (the diarizer sometimes splits a person).
public struct VoiceSuggestion: Identifiable, Equatable, Sendable {
    public var id: String { meetingID + "/" + labels.joined(separator: "+") }
    /// The meeting it was computed for: accepting it can never write into another meeting.
    public let meetingID: String
    public let labels: [String]
    public let name: String
    public let score: Double
}

public struct VoicePerson: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let meetings: Int
    public let forgotten: Bool
}

extension LibraryModel {
    /// Suggestions for unnamed voices of the open meeting. Nothing is written until the user confirms.
    public func loadVoiceSuggestions() async {
        voiceGeneration += 1
        let generation = voiceGeneration
        guard voiceSuggest, let meeting = selected, meeting.stage == .transcribed else {
            voiceSuggestions = []
            return
        }
        let json = await runVoice(["voice-suggest", meeting.dir.path])
        // A newer request (another meeting, a name just given, a "bukan dia") supersedes this answer.
        guard generation == voiceGeneration, selectedID == meeting.id else { return }
        let named = Set(annotations.speakers.keys)
        let usedNames = Set(annotations.speakers.values.map { $0.lowercased() })
        voiceSuggestions = (json?["suggestions"] as? [[String: Any]] ?? []).compactMap { entry -> VoiceSuggestion? in
            guard let labels = entry["labels"] as? [String], let name = entry["name"] as? String,
                  !labels.isEmpty, labels.allSatisfy({ !named.contains($0) }), !usedNames.contains(name.lowercased()) else { return nil }
            return VoiceSuggestion(meetingID: meeting.id, labels: labels, name: name, score: entry["score"] as? Double ?? 0)
        }
    }

    /// "Ya, ini dia": the name goes on every label of the group, which also makes it part of that person's voiceprint.
    public func acceptVoice(_ suggestion: VoiceSuggestion) {
        guard suggestion.meetingID == selectedID, !busy else { return }
        if setName(suggestion.name, for: suggestion.labels) {
            voiceSuggestions.removeAll { $0 == suggestion }
        }
    }

    /// "Bukan dia": never suggested again for these labels.
    public func rejectVoice(_ suggestion: VoiceSuggestion) {
        guard let meeting = selected, suggestion.meetingID == meeting.id, !busy else { return }
        voiceSuggestions.removeAll { $0 == suggestion }
        voiceGeneration += 1      // an answer already on its way may still contain this suggestion
        Task {
            for label in suggestion.labels {
                _ = await worker.run(["voice-reject", meeting.dir.path, "--label", label, "--name", suggestion.name])
            }
            await loadVoiceSuggestions()
        }
    }

    public func loadVoicePeople() async {
        let json = await runVoice(["voice-people"])
        voicePeople = (json?["people"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let name = entry["name"] as? String else { return nil }
            return VoicePerson(name: name, meetings: entry["meetings"] as? Int ?? 0, forgotten: entry["forgotten"] as? Bool ?? false)
        }
    }

    public func setVoiceSuggest(_ on: Bool) async {
        let previous = voiceSuggest
        voiceSuggest = on
        let result = await worker.run(["settings-set", "--voice-suggest", on ? "on" : "off"])
        if result.exitCode != 0 { voiceSuggest = previous; alert = L("Pengaturan tidak tersimpan: \(result.stderrTail)") }
        await loadVoiceSuggestions()
    }

    public func forgetVoice(_ person: VoicePerson, forget: Bool) async {
        var args = ["voice-forget", "--name", person.name]
        if !forget { args.append("--undo") }
        _ = await worker.run(args)
        await loadVoicePeople()
        await loadVoiceSuggestions()
    }

    /// Deletes every voice fingerprint and switches the feature off (names already in transcripts stay).
    public func forgetAllVoices() async {
        let result = await worker.run(["voice-forget-all"])
        if result.exitCode == 0 {
            voiceSuggest = false
            voiceSuggestions = []
        } else {
            alert = L("Gagal menghapus data suara: \(result.stderrTail)")
            voiceSuggest = AppSettings.load(from: stateDir).voiceSuggest ?? (AppDefaults.edition == .full)
        }
        await loadVoicePeople()
    }

    private func runVoice(_ arguments: [String]) async -> [String: Any]? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-voice-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        _ = await worker.run(arguments + ["--out", out.path])
        return (try? Data(contentsOf: out)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}
