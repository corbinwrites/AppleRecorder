import Foundation
import AVFoundation
import CoreAudio
import Darwin
import Core
import Capture
import Transcribe
import Enhance

public enum SelfTest {
    public static func runIfRequested() {
        let args = CommandLine.arguments
        guard let testIndex = args.firstIndex(of: "--selftest"), testIndex + 1 < args.count else {
            return
        }
        let testName = args[testIndex + 1]
        let outPath: String? = {
            guard let outIndex = args.firstIndex(of: "--out"), outIndex + 1 < args.count else { return nil }
            return args[outIndex + 1]
        }()

        Task.detached {
            let result = await runTest(named: testName)
            writeResult(result, to: outPath)
            exit(0)
        }
        dispatchMain()
    }

    private struct Result: Codable {
        var test: String
        var status: String
        var message: String
        var metrics: [String: String]
    }

    private static func writeResult(_ result: Result, to outPath: String?) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(result) else { return }
        if let outPath {
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        } else if let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    private static func runTest(named name: String) async -> Result {
        switch name {
        case "permissions":
            return await testPermissions()
        case "finalize-synthetic":
            return testFinalizeSynthetic()
        case "mic-probe":
            return testMicProbe()
        case "capture-tone":
            return await testCaptureTone(durationSeconds: 3.0, testName: "capture-tone", checkCPU: false)
        case "cpu-60s":
            return await testCaptureTone(durationSeconds: 60.0, testName: "cpu-60s", checkCPU: true)
        case "transcribe-say":
            return await testTranscribeSay()
        case "enhance-synthetic":
            return await testEnhanceSynthetic()
        case "all":
            return await runAll()
        default:
            return Result(test: name, status: "fail", message: "Unknown selftest: \(name)", metrics: [:])
        }
    }

    private static func runAll() async -> Result {
        let order = ["permissions", "finalize-synthetic", "mic-probe", "capture-tone", "cpu-60s", "transcribe-say", "enhance-synthetic"]
        var metrics: [String: String] = [:]
        var failures: [String] = []
        for item in order {
            let r = await runTest(named: item)
            metrics[item] = "\(r.status): \(r.message)"
            if r.status == "fail" {
                failures.append("\(item): \(r.message)")
            }
        }
        if failures.isEmpty {
            return Result(test: "all", status: "pass", message: "All non-skipped tests passed", metrics: metrics)
        }
        return Result(test: "all", status: "fail", message: failures.joined(separator: "; "), metrics: metrics)
    }

    private static func testPermissions() async -> Result {
        let micStatus: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micStatus = "authorized"
        case .denied: micStatus = "denied"
        case .restricted: micStatus = "restricted"
        case .notDetermined: micStatus = "notDetermined"
        @unknown default: micStatus = "unknown"
        }
        let fm = FoundationNotesGenerator.availability()
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let settingsURL = appSupport.appendingPathComponent("AppleRecorder/settings.json")
        let settings = await SettingsStore(fileURL: settingsURL).load()
        return Result(
            test: "permissions",
            status: "pass",
            message: "mic=\(micStatus), appleIntelligence=\(fm.ok ? "available" : (fm.reason ?? "unavailable"))",
            metrics: [
                "mic": micStatus,
                "appleIntelligence": fm.ok ? "available" : (fm.reason ?? "unavailable"),
                "notesFolder": settings.notesFolderPath != nil ? "configured" : "default",
                "audioFolder": settings.audioFolderPath != nil ? "configured" : "default"
            ]
        )
    }

    private static func testFinalizeSynthetic() -> Result {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ar-selftest-finalize-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let micURL = dir.appendingPathComponent("mic.caf")
            let appURL = dir.appendingPathComponent("app.caf")
            let outURL = dir.appendingPathComponent("out.m4a")
            try writeSineCAF(url: micURL, frequency: 440, duration: 2.0, sampleRate: 48_000)
            try writeSineCAF(url: appURL, frequency: 880, duration: 2.0, sampleRate: 48_000)
            let report = try Finalizer.finalize(
                mic: TrackInput(url: micURL, startNanos: 1_000_000),
                app: TrackInput(url: appURL, startNanos: 1_000_000),
                to: outURL
            )
            let durationOK = abs(report.durationSeconds - 2.0) <= 0.15
            let channels = try readStereoChannels(url: outURL)
            let p0_440 = goertzelPower(channels.ch0, sampleRate: 48_000, freq: 440)
            let p0_880 = goertzelPower(channels.ch0, sampleRate: 48_000, freq: 880)
            let p1_880 = goertzelPower(channels.ch1, sampleRate: 48_000, freq: 880)
            let p1_440 = goertzelPower(channels.ch1, sampleRate: 48_000, freq: 440)
            let purityOK = p0_440 > p0_880 * 100 && p1_880 > p1_440 * 100
            let ok = durationOK && purityOK
            return Result(
                test: "finalize-synthetic",
                status: ok ? "pass" : "fail",
                message: ok ? "Finalizer channel purity and duration verified" : "Purity or duration check failed",
                metrics: [
                    "duration": String(format: "%.3f", report.durationSeconds),
                    "ch0Ratio": String(format: "%.1f", p0_440 / max(p0_880, 1e-12)),
                    "ch1Ratio": String(format: "%.1f", p1_880 / max(p1_440, 1e-12))
                ]
            )
        } catch {
            return Result(test: "finalize-synthetic", status: "fail", message: error.localizedDescription, metrics: [:])
        }
    }

    private static func testMicProbe() -> Result {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            return Result(test: "mic-probe", status: "skipped", message: "grant Microphone", metrics: [:])
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ar-selftest-mic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let mic = try MicSession()
            let url = dir.appendingPathComponent("mic.caf")
            let maxPeak = LockBox<Float>(0)
            let writer = try TrackWriter(ring: mic.ring, channels: mic.channels, sampleRate: mic.sampleRate, url: url) { peak, _ in
                maxPeak.withLock { current in
                    if peak > current { current = peak }
                }
            }
            writer.start()
            try mic.start()
            Thread.sleep(forTimeInterval: 2.1)
            mic.stop()
            let frames = try writer.stopAndFlush()
            let peak = maxPeak.withLock { $0 }
            let ok = frames >= 90_000 && peak > 0
            return Result(
                test: "mic-probe",
                status: ok ? "pass" : "fail",
                message: ok ? "Mic probe captured \(frames) frames" : "Insufficient frames (\(frames)) or all-zero audio (peak=\(peak))",
                metrics: ["frames": "\(frames)", "peak": String(format: "%.5f", peak)]
            )
        } catch {
            return Result(test: "mic-probe", status: "fail", message: error.localizedDescription, metrics: [:])
        }
    }

    private static func testCaptureTone(durationSeconds: Double, testName: String, checkCPU: Bool) async -> Result {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ar-selftest-tap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let toneURL = dir.appendingPathComponent("tone.wav")
            try writeSineCAF(url: toneURL, frequency: 440, duration: durationSeconds + 5.0, sampleRate: 48_000, asWAV: true)

            let afplay = Process()
            afplay.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            afplay.arguments = [toneURL.path]
            try afplay.run()
            defer {
                if afplay.isRunning { afplay.terminate() }
            }

            let pid = afplay.processIdentifier
            var targetObjectIDs: [UInt32] = []
            for _ in 0..<40 {
                let procs = AudioProcessEnumerator.list()
                let matches = procs.filter { $0.pid == pid }
                if !matches.isEmpty {
                    targetObjectIDs = matches.map(\.objectID)
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !targetObjectIDs.isEmpty else {
                return Result(test: testName, status: "fail", message: "Could not find afplay audio process (pid \(pid))", metrics: [:])
            }

            let tap = try TapSession(processObjectIDs: targetObjectIDs)
            let outCAF = dir.appendingPathComponent("tap.caf")
            let maxPeak = LockBox<Float>(0)
            let detectorState = LockBox(ZeroRunDetector(sampleRate: tap.sampleRate))
            let trippedBox = LockBox<Bool>(false)
            let writer = try TrackWriter(ring: tap.ring, channels: tap.channels, sampleRate: tap.sampleRate, url: outCAF) { peak, frames in
                maxPeak.withLock { if peak > $0 { $0 = peak } }
                let tripped = detectorState.withLock { $0.feed(peak: peak, frames: frames, outputRunning: true) }
                if tripped { trippedBox.withLock { $0 = true } }
            }

            let startCPU = processCPUTimeSeconds()
            let startWall = Date()
            writer.start()
            try tap.start()
            try await Task.sleep(for: .seconds(durationSeconds))
            tap.stop()
            let frames = try writer.stopAndFlush()
            let wall = Date().timeIntervalSince(startWall)
            let cpu = processCPUTimeSeconds() - startCPU
            let cpuRatio = wall > 0 ? cpu / wall : 1.0

            let peak = maxPeak.withLock { $0 }
            if frames == 0 || peak == 0 {
                return Result(
                    test: testName,
                    status: "fail",
                    message: "zero buffers: System Audio Recording permission missing or stale",
                    metrics: ["frames": "\(frames)", "peak": "\(peak)"]
                )
            }

            let samples = try readMonoSamples(url: outCAF)
            let p440 = goertzelPower(samples, sampleRate: tap.sampleRate, freq: 440)
            let p880 = goertzelPower(samples, sampleRate: tap.sampleRate, freq: 880)
            let goertzelOK = p440 > p880 * 50
            let dropped = writer.droppedSamples
            let tripped = trippedBox.withLock { $0 }
            let cpuOK = !checkCPU || cpuRatio < 0.10

            let ok = peak > 0.05 && goertzelOK && !tripped && dropped == 0 && cpuOK
            return Result(
                test: testName,
                status: ok ? "pass" : "fail",
                message: ok ? "\(testName) passed" : "Check failed (peak=\(peak), goertzelOK=\(goertzelOK), tripped=\(tripped), dropped=\(dropped), cpu=\(cpuRatio))",
                metrics: [
                    "frames": "\(frames)",
                    "peak": String(format: "%.4f", peak),
                    "goertzelRatio": String(format: "%.1f", p440 / max(p880, 1e-12)),
                    "dropped": "\(dropped)",
                    "cpuPercent": String(format: "%.2f", cpuRatio * 100)
                ]
            )
        } catch {
            return Result(test: testName, status: "fail", message: error.localizedDescription, metrics: [:])
        }
    }

    private static func testTranscribeSay() async -> Result {
        if ProcessInfo.processInfo.environment["AR_NO_NETWORK"] == "1" {
            return Result(test: "transcribe-say", status: "skipped", message: "AR_NO_NETWORK=1", metrics: [:])
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ar-selftest-say-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let aiff = dir.appendingPathComponent("speech.aiff")
            let caf = dir.appendingPathComponent("speech.caf")
            let m4a = dir.appendingPathComponent("speech.m4a")

            try runProcess("/usr/bin/say", ["-o", aiff.path, "The quarterly budget review is on Friday and Sarah owns the action item."])
            try runProcess("/usr/bin/afconvert", ["-f", "caff", "-d", "LEI16@48000", "-c", "1", aiff.path, caf.path])
            _ = try Finalizer.finalize(mic: TrackInput(url: caf, startNanos: 0), app: nil, to: m4a)

            let engine = WhisperEngine(modelName: "tiny")
            let orchestrator = TranscribeOrchestrator(engine: engine)
            let segments = try await orchestrator.transcribe(audioFile: m4a, mode: .micOnly, tempDirectory: dir)
            await engine.unload()

            let combined = segments.map(\.text).joined(separator: " ").lowercased()
            let keywords = ["quarterly", "budget", "friday", "sarah", "action"]
            let hits = keywords.filter { combined.contains($0) }.count
            let ok = hits >= 3
            return Result(
                test: "transcribe-say",
                status: ok ? "pass" : "fail",
                message: ok ? "Matched \(hits)/5 keywords" : "Only matched \(hits)/5 keywords: \(combined)",
                metrics: ["hits": "\(hits)"]
            )
        } catch {
            return Result(test: "transcribe-say", status: "fail", message: error.localizedDescription, metrics: [:])
        }
    }

    private static func testEnhanceSynthetic() async -> Result {
        let fm = FoundationNotesGenerator.availability()
        guard fm.ok else {
            return Result(test: "enhance-synthetic", status: "skipped", message: fm.reason ?? "Apple Intelligence unavailable", metrics: [:])
        }
        let segments: [TranscriptSegment] = [
            TranscriptSegment(start: 0, end: 30, text: "Let's review the quarterly budget and engineering timeline.", speaker: .me),
            TranscriptSegment(start: 30, end: 60, text: "Sarah will prepare the final budget spreadsheet by Friday.", speaker: .them),
            TranscriptSegment(start: 60, end: 120, text: "Great, we decided to freeze new scope until the release ships.", speaker: .me),
            TranscriptSegment(start: 120, end: 300, text: "Open question: should we schedule the customer beta for next Monday?", speaker: .them)
        ]
        let start = Date()
        let pipeline = NotesPipeline(generator: FoundationNotesGenerator(), counter: FMTokenCounter())
        let result = await pipeline.run(segments: segments, userNotes: "Quarterly planning") { _ in }
        let elapsed = Date().timeIntervalSince(start)
        let summaryOK = !(result.notes?.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let sarahOK = result.notes?.actionItems.contains(where: { $0.localizedCaseInsensitiveContains("Sarah") }) ?? false
        let ok = summaryOK && sarahOK && result.warnings.isEmpty && elapsed < 120
        return Result(
            test: "enhance-synthetic",
            status: ok ? "pass" : "fail",
            message: ok ? "Enhanced synthetic transcript in \(String(format: "%.1f", elapsed)) s" : "Enhance check failed (summaryOK=\(summaryOK), sarahOK=\(sarahOK), warnings=\(result.warnings.count))",
            metrics: ["elapsedSeconds": String(format: "%.2f", elapsed)]
        )
    }

    // MARK: - Helpers

    private static func runProcess(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "SelfTest", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(path) exited \(p.terminationStatus)"])
        }
    }

    private static func processCPUTimeSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
        return user + sys
    }

    private static func writeSineCAF(url: URL, frequency: Double, duration: Double, sampleRate: Double, asWAV: Bool = false) throws {
        let frames = Int(duration * sampleRate)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let ch = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            ch[i] = 0.5 * Float(sin(2.0 * .pi * frequency * Double(i) / sampleRate))
        }
        try file.write(from: buffer)
        _ = asWAV
    }

    private static func readMonoSamples(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let count = AVAudioFrameCount(file.length)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: file.fileFormat.sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let ch = buffer.floatChannelData?[0] else { return [] }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
    }

    private static func readStereoChannels(url: URL) throws -> (ch0: [Float], ch1: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let count = AVAudioFrameCount(file.length)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: file.fileFormat.sampleRate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let data = buffer.floatChannelData else { return ([], []) }
        try file.read(into: buffer)
        let n = Int(buffer.frameLength)
        return (
            Array(UnsafeBufferPointer(start: data[0], count: n)),
            Array(UnsafeBufferPointer(start: data[1], count: n))
        )
    }

    private static func goertzelPower(_ samples: [Float], sampleRate: Double, freq: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        let omega = 2.0 * .pi * freq / sampleRate
        let coeff = 2.0 * cos(omega)
        var q0 = 0.0, q1 = 0.0, q2 = 0.0
        for s in samples {
            q0 = coeff * q1 - q2 + Double(s)
            q2 = q1
            q1 = q0
        }
        return q1 * q1 + q2 * q2 - q1 * q2 * coeff
    }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
