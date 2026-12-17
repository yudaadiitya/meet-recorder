import RecorderCore
import SwiftUI

/// The meeting's player as "jejak pembicara": one lane per speaker showing when they talked, ticks where the summary
/// and action items point, a play head that follows the audio. Click a lane to jump there.
struct SpeakerLanesCard: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var player: AudioPlayerModel

    private var lanes: [SpeakerLane] { SpeakerLanes.build(model.lines) }
    private var length: Double { max(player.duration, model.lines.last?.end ?? 0, 1) }

    /// Moments the summary points and action items rely on.
    private var cites: [Double] {
        guard let summary = model.summary, summary.isOK else { return [] }
        let points = summary.summary.indices.compactMap { summary.pointTime($0) }
        let items = summary.actionItems.filter(\.include).compactMap { SpeakerLanes.seconds($0.evidence.at) }
        return (points + items).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.voiceSuggestions.isEmpty { voiceSuggestions.padding(.bottom, 4) }
            GeometryReader { geo in
                let width = max(geo.size.width - Self.labelWidth - 12, 1)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(cites.enumerated()), id: \.offset) { _, t in
                        Button { player.play(from: t) } label: {
                            Capsule().fill(Theme.cyan).frame(width: 2, height: 10).frame(width: 12, height: 12)
                        }
                        .buttonStyle(.plain)
                        .help("Dikutip ringkasan · \(Clock.timestamp(t))")
                        .offset(x: Self.labelWidth + 12 + width * t / length - 6)
                    }
                }
            }
            .frame(height: 12)

            VStack(spacing: 6) {
                ForEach(lanes) { lane in laneRow(lane) }
            }
            .overlay(alignment: .topLeading) {
                // The overlay takes the lanes' own size, so the play head never stretches the card.
                GeometryReader { geo in
                    let width = max(geo.size.width - Self.labelWidth - 12, 1)
                    Rectangle().fill(Theme.text)
                        .frame(width: 2, height: geo.size.height + 8)
                        .offset(x: Self.labelWidth + 12 + width * min(player.currentTime, length) / length - 1, y: -4)
                        .animation(.linear(duration: 0.2), value: player.currentTime)
                }
                .allowsHitTesting(false)
            }
            controls
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surface))
    }

    static let labelWidth: CGFloat = 132

    /// "Dikenali dari suara": a name per unnamed voice, kept only when the user confirms it.
    private var voiceSuggestions: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label("Dikenali dari suara", systemImage: "waveform.badge.magnifyingglass")
                .font(.caption.weight(.semibold)).foregroundStyle(Theme.text2)
                .help("Tebakan dari sidik suara meeting lain yang sudah Anda beri nama. Tersimpan hanya setelah Anda menekan ✓.")
            FlowLayout(spacing: 6, centered: false) {
                ForEach(model.voiceSuggestions) { suggestion in
                    HStack(spacing: 6) {
                        Text("\(suggestion.labels.joined(separator: " + ")) → \(suggestion.name)?")
                            .font(.caption.weight(.semibold)).foregroundStyle(Theme.text)
                        Button { model.acceptVoice(suggestion) } label: {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                .frame(width: 20, height: 20).background(Circle().fill(Theme.accentFill))
                        }
                        .buttonStyle(.plain).help(L("Ya, ini \(suggestion.name)"))
                        .accessibilityLabel(L("Ya, ini \(suggestion.name)"))
                        Button { model.rejectVoice(suggestion) } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.text2)
                                .frame(width: 20, height: 20).background(Circle().strokeBorder(Theme.borderStrong))
                        }
                        .buttonStyle(.plain).help(L("Bukan \(suggestion.name)"))
                        .accessibilityLabel(L("Bukan \(suggestion.name)"))
                    }
                    .disabled(model.busy)
                    .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 3)
                    .background(Capsule().fill(Theme.accentSubtle))
                    .clipShape(Capsule())
                }
            }
        }
    }

    private func laneRow(_ lane: SpeakerLane) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle().fill(SpeakerColor.color(for: lane.label)).frame(width: 6, height: 6)
                if lane.label == "Saya" {
                    Text("Saya").font(.body.weight(.semibold)).foregroundStyle(SpeakerColor.color(for: lane.label))
                } else {
                    NameMenu(current: model.annotations.speakers[lane.label], suggestions: model.nameSuggestions,
                             disabled: model.busy, placeholder: lane.label) { model.setName($0, for: lane.label) }
                        .menuStyle(.borderlessButton).fixedSize()
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(SpeakerColor.color(for: lane.label))
                        .help("\(lane.label): ganti nama")
                }
                Spacer(minLength: 0)
                Text("\(Int((lane.share * 100).rounded()))%").font(.caption2).monospacedDigit().foregroundStyle(Theme.text3)
            }
            .frame(width: Self.labelWidth)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(Theme.hover)
                    ForEach(Array(lane.spans.enumerated()), id: \.offset) { _, span in
                        let active = span.contains(player.currentTime)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(SpeakerColor.color(for: lane.label).opacity(active ? 1 : 0.6))
                            .frame(width: max(2, geo.size.width * (span.upperBound - span.lowerBound) / length))
                            .offset(x: geo.size.width * span.lowerBound / length)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { location in player.play(from: length * Double(location.x / geo.size.width)) }
            }
            .frame(height: 14)
            .help("Klik untuk memutar dari titik ini")
        }
        .frame(height: 20)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.bg)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Theme.text))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityLabel(player.isPlaying ? L("Jeda") : L("Putar"))
            Text(Clock.timestamp(player.currentTime)).font(.callout.weight(.semibold)).monospacedDigit()
            Text("/ \(Clock.timestamp(length))").font(.caption).monospacedDigit().foregroundStyle(Theme.text3)
            if !player.available {
                Text("Audio tidak tersedia (dihapus setelah masa simpan)").font(.caption).foregroundStyle(Theme.text2)
            }
            Spacer()
            Picker("Kecepatan", selection: $player.rate) {
                Text("1×").tag(Float(1))
                Text("1,5×").tag(Float(1.5))
                Text("2×").tag(Float(2))
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .disabled(!player.available)
        .padding(.top, 4)
    }
}
