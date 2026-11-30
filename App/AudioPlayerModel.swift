import Foundation
import AVFoundation
import Observation
import Capture

@Observable
@MainActor
public final class AudioPlayerModel {
    public var isPlaying = false
    public var centered = false {
        didSet {
            if oldValue != centered {
                reloadForCenter()
            }
        }
    }
    public var position: TimeInterval = 0
    public var duration: TimeInterval = 0
    public var isAudioAvailable: Bool { originalURL != nil }

    private var player: AVAudioPlayer?
    private var originalURL: URL?
    private var tempDirectory: URL?
    private var timer: Timer?

    public init() {}

    public func load(_ url: URL?, tempDirectory: URL? = nil) {
        stop()
        originalURL = url
        self.tempDirectory = tempDirectory
        position = 0
        duration = 0
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            player = nil
            return
        }
        let target = centered ? (centeredFileURL() ?? url) : url
        loadPlayer(with: target, seekTo: 0, resume: false)
    }

    public func toggle() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopTimer()
        } else {
            if player.currentTime >= player.duration - 0.05 {
                player.currentTime = 0
                position = 0
            }
            player.play()
            isPlaying = true
            startTimer()
        }
    }

    public func seek(to time: TimeInterval) {
        let clamped = min(max(0, time), max(duration, 0))
        position = clamped
        player?.currentTime = clamped
    }

    public func stop() {
        player?.stop()
        isPlaying = false
        stopTimer()
    }

    private func reloadForCenter() {
        guard let originalURL else { return }
        let wasPlaying = isPlaying
        let savedPosition = position
        if centered {
            guard let centeredURL = centeredFileURL() else { return }
            if !FileManager.default.fileExists(atPath: centeredURL.path) {
                do {
                    try FileManager.default.createDirectory(at: centeredURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try CenteredMix.write(from: originalURL, to: centeredURL)
                } catch {
                    return
                }
            }
            loadPlayer(with: centeredURL, seekTo: savedPosition, resume: wasPlaying)
        } else {
            loadPlayer(with: originalURL, seekTo: savedPosition, resume: wasPlaying)
        }
    }

    private func centeredFileURL() -> URL? {
        tempDirectory?.appendingPathComponent("centered.wav")
    }

    private func loadPlayer(with url: URL, seekTo: TimeInterval, resume: Bool) {
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.prepareToPlay()
            player = p
            duration = p.duration
            let clamped = min(max(0, seekTo), max(p.duration, 0))
            p.currentTime = clamped
            position = clamped
            if resume {
                p.play()
                isPlaying = true
                startTimer()
            } else {
                isPlaying = false
                stopTimer()
            }
        } catch {
            player = nil
            isPlaying = false
            stopTimer()
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.position = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    self.stopTimer()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
