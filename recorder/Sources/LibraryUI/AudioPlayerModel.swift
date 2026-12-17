import AVFoundation
import Foundation

/// Plays mic + system tracks of a session together (archived .m4a, or raw .caf before archiving).
@MainActor
public final class AudioPlayerModel: ObservableObject {
    @Published public private(set) var available = false
    @Published public private(set) var isPlaying = false
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public var rate: Float = 1 {
        didSet { if isPlaying { player?.rate = rate } }
    }

    private var player: AVPlayer?
    private var observer: Any?
    private var loadedDir: URL?

    public init() {}

    public func load(_ dir: URL) async {
        guard dir != loadedDir else { return }
        stop()
        loadedDir = dir
        let composition = AVMutableComposition()
        for track in ["mic", "system"] {
            guard let url = ["m4a", "caf"].map({ dir.appendingPathComponent("\(track).\($0)") })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { continue }
            let asset = AVURLAsset(url: url)
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  let length = try? await asset.load(.duration),
                  let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            try? target.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: source, at: .zero)
        }
        guard loadedDir == dir else { return }  // another meeting was selected meanwhile
        available = !composition.tracks.isEmpty
        duration = composition.duration.seconds.isFinite ? composition.duration.seconds : 0
        currentTime = 0
        guard available else { return }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: composition))
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                self?.currentTime = time.seconds
                self?.isPlaying = (self?.player?.rate ?? 0) > 0
            }
        }
        self.player = player
    }

    public func toggle() {
        guard let player else { return }
        if isPlaying { player.pause() } else { player.rate = rate }
        isPlaying.toggle()
    }

    public func play(from seconds: Double) {
        guard let player else { return }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.rate = rate
        isPlaying = true
        currentTime = seconds
    }

    public func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
    }

    public func stop() {
        player?.pause()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        player = nil
        loadedDir = nil
        available = false
        isPlaying = false
        currentTime = 0
        duration = 0
    }
}
