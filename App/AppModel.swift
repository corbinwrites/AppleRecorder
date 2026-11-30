import Foundation
import AppKit
import AVFoundation
import Observation
import SwiftUI
import os
import Core
import Capture
import Transcribe
import Enhance
import Output
import Theme
import Pipeline

public enum SignalState: Sendable, Equatable {
    case unknown, ok, noSignal
}

public struct Banner: Identifiable, Sendable {
    public let id = UUID()
    public var text: String
    public var actionTitle: String?
    public var action: (@MainActor @Sendable () -> Void)?

    public init(text: String, actionTitle: String? = nil, action: (@MainActor @Sendable () -> Void)? = nil) {
        self.text = text
        self.actionTitle = actionTitle
        self.action = action
    }
}

@Observable
@MainActor
public final class AppModel {
    private static let logger = Logger(subsystem: "io.github.corbinwrites.AppleRecorder", category: "AppModel")

    public var settings = AppSettings() {
        didSet {
            if !isBootstrapping && oldValue != settings {
                scheduleSettingsSave()
            }
        }
    }
    public private(set) var sessions: [Session] = []
    public var selectedID: UUID? {
        didSet {
            if oldValue != selectedID {
                Task { await handleSelectionChange(oldID: oldValue, newID: selectedID) }
            }
        }
    }
    public var notesText = "" {
        didSet {
            if !isLoadingNotes && oldValue != notesText {
                scheduleNotesAutosave()
            }
        }
    }
    public var searchText = ""
    public var capsule: CapsuleState = .idle {
        didSet {
            if oldValue != capsule {
                NSApplication.shared.dockTile.badgeLabel = isRecording ? "REC" : nil
                AccessibilityNotification.Announcement(capsuleAnnouncement).post()
            }
        }
    }
    public var progress: Double = 0.0
    public var elapsed: TimeInterval = 0
    public var levels: (mic: Float, app: Float) = (0, 0)
    public var signal: SignalState = .unknown
    public var banners: [Banner] = []
    public var mode: CaptureMode = .appAndMic
    public var sources: [AppEntry] = []
    public var selectedSource: AppEntry.ID?
    public var micDevices: [AudioInputDevice] = []
    public var selectedMicID: UInt32?
    public var transcript: [TranscriptSegment] = []

    public var showInspector = false
    public var showCommandPalette = false
    public var sessionToDelete: Session?
    public var showDiscardConfirmation = false

    public let player = AudioPlayerModel()

    public var needsConsent: Bool { !settings.consentAcknowledged }
    public var isRecording: Bool { capsule == .recording }
    public var canProcess: Bool {
        if case .stopped = capsule { return true }
        if case .done = capsule { return true }
        if case .failed = capsule { return true }
        return false
    }

    public var selectedSession: Session? {
        guard let selectedID else { return nil }
        return sessions.first { $0.id == selectedID }
    }

    public var filteredSessions: [Session] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sessions }
        return sessions.filter { s in
            if s.title.localizedCaseInsensitiveContains(query) { return true }
            if s.id == selectedID && notesText.localizedCaseInsensitiveContains(query) { return true }
            if s.id == selectedID && transcript.contains(where: { $0.text.localizedCaseInsensitiveContains(query) }) { return true }
            return false
        }
    }

    public var activeTheme: Theme? {
        BuiltInThemes.theme(id: settings.themeID)
    }

    private let store: FileSessionStore
    private let settingsStore: SettingsStore
    private var isBootstrapping = true
    private var isLoadingNotes = false
    private var settingsSaveTask: Task<Void, Never>?
    private var notesSaveTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?
    private var recordingTimer: Timer?
    private var recordingStartDate: Date?

    private var activeMic: MicSession?
    private var activeTap: TapSession?
    private var micWriter: TrackWriter?
    private var appWriter: TrackWriter?
    private var micTempURL: URL?
    private var appTempURL: URL?
    private var recordingSessionID: UUID?
    private var zeroDetector = ZeroRunDetector(sampleRate: 48_000)

    public init() {
        let isFreshUITest = CommandLine.arguments.contains("--uitest-fresh-store")
        let rootDir: URL
        if isFreshUITest {
            rootDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("AppleRecorder-UITest-\(UUID().uuidString)", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            rootDir = appSupport.appendingPathComponent("AppleRecorder", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        self.store = FileSessionStore(root: rootDir)
        self.settingsStore = SettingsStore(fileURL: rootDir.appendingPathComponent("settings.json"))

        Task { await bootstrap(isFreshUITest: isFreshUITest, rootDir: rootDir) }
    }

    private func bootstrap(isFreshUITest: Bool, rootDir: URL) async {
        var loaded = await settingsStore.load()
        if !isFreshUITest {
            if loaded.notesFolderPath == nil {
                let defaultNotes = rootDir.appendingPathComponent("Notes", isDirectory: true)
                try? FileManager.default.createDirectory(at: defaultNotes, withIntermediateDirectories: true)
                loaded.notesFolderPath = defaultNotes.path
            }
            if loaded.audioFolderPath == nil {
                let defaultAudio = rootDir.appendingPathComponent("Audio", isDirectory: true)
                try? FileManager.default.createDirectory(at: defaultAudio, withIntermediateDirectories: true)
                loaded.audioFolderPath = defaultAudio.path
            }
        }
        settings = loaded
        mode = loaded.defaultMode
        isBootstrapping = false

        refreshSources()

        let recovered = (try? await store.recoverInterrupted()) ?? []
        for s in recovered {
            addBanner(Banner(text: "Recovered interrupted session \"\(s.title)\". Audio and notes were preserved."))
        }

        await reloadSessions()
        if let first = sessions.first {
            selectedID = first.id
        }
    }

    // MARK: - Sessions & Notes

    public func reloadSessions() async {
        sessions = (try? await store.list()) ?? []
    }

    public func newSession() {
        Task {
            do {
                let created = try await store.create(title: "Untitled meeting", mode: mode)
                await reloadSessions()
                selectedID = created.id
                notesText = ""
                transcript = []
                capsule = .idle
                player.load(nil)
            } catch {
                Self.logger.error("Failed to create session: \(error.localizedDescription)")
            }
        }
    }

    private func handleSelectionChange(oldID: UUID?, newID: UUID?) async {
        if let oldID {
            try? await store.saveNotes(notesText, for: oldID)
        }
        guard let newID, let session = sessions.first(where: { $0.id == newID }) else {
            isLoadingNotes = true
            notesText = ""
            isLoadingNotes = false
            transcript = []
            player.load(nil)
            capsule = .idle
            return
        }
        isLoadingNotes = true
        notesText = (try? await store.loadNotes(for: newID)) ?? ""
        isLoadingNotes = false

        transcript = loadTranscriptSync(for: newID) ?? []
        if !transcript.isEmpty {
            showInspector = true
        }
        let tempDir = store.sessionDirectory(for: newID)
        if let path = session.audioPath {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) {
                player.load(url, tempDirectory: tempDir)
            } else {
                player.load(nil)
                addBanner(Banner(text: "Audio file missing for \"\(session.title)\".", actionTitle: "Locate file…") { [weak self] in
                    self?.locateMissingAudio(for: newID)
                })
            }
        } else {
            player.load(nil)
        }
        capsule = capsuleState(session: session.state, stage: nil, failedStage: session.failure?.stage)
    }

    public func acknowledgeConsent() {
        settings.consentAcknowledged = true
        saveSettingsNow()
    }

    // MARK: - Sources

    public func refreshSources() {
        let list = AudioProcessEnumerator.list()
        sources = ProcessCatalog.group(list)
        if selectedSource == nil || !sources.contains(where: { $0.id == selectedSource }) {
            selectedSource = sources.first(where: { $0.isRunningOutput })?.id ?? sources.first?.id
        }
        micDevices = AudioInputDeviceEnumerator.list()
        if let selectedMicID, !micDevices.contains(where: { $0.id == selectedMicID }) {
            self.selectedMicID = nil
        }
    }

    // MARK: - Recording

    public func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard settings.consentAcknowledged else { return }
        guard let audioFolder = resolvedAudioFolder(forRecording: true) else { return }
        if !checkDiskSpaceOK(at: audioFolder) { return }

        if mode.hasApp {
            refreshSources()
            guard let sourceID = selectedSource,
                  let entry = sources.first(where: { $0.id == sourceID }),
                  !entry.objectIDs.isEmpty else {
                addBanner(Banner(text: "Select a source app to record."))
                return
            }
        }

        Task {
            do {
                let targetSession: Session
                if let current = selectedSession, current.state == .idle, current.audioPath == nil {
                    targetSession = current
                } else {
                    targetSession = try await store.create(title: "Untitled meeting", mode: mode)
                    await reloadSessions()
                    selectedID = targetSession.id
                }

                let recDir = store.sessionDirectory(for: targetSession.id).appendingPathComponent("recording", isDirectory: true)
                try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
                let micURL = recDir.appendingPathComponent("mic.caf")
                let appURL = recDir.appendingPathComponent("app.caf")
                try? FileManager.default.removeItem(at: micURL)
                try? FileManager.default.removeItem(at: appURL)

                if mode.hasMic {
                    let mic = try MicSession(deviceID: selectedMicID)
                    let writer = try TrackWriter(ring: mic.ring, channels: mic.channels, sampleRate: mic.sampleRate, url: micURL) { [weak self] peak, _ in
                        Task { @MainActor [weak self] in
                            self?.levels.mic = peak
                        }
                    }
                    writer.start()
                    try mic.start()
                    activeMic = mic
                    micWriter = writer
                    micTempURL = micURL
                }

                if mode.hasApp, let sourceID = selectedSource, let entry = sources.first(where: { $0.id == sourceID }) {
                    let tap = try TapSession(processObjectIDs: entry.objectIDs)
                    zeroDetector = ZeroRunDetector(sampleRate: tap.sampleRate)
                    let sourceName = entry.displayName
                    let writer = try TrackWriter(ring: tap.ring, channels: tap.channels, sampleRate: tap.sampleRate, url: appURL) { [weak self] peak, frames in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.levels.app = peak
                            if peak > 0 { self.signal = .ok }
                            if self.zeroDetector.feed(peak: peak, frames: frames, outputRunning: true) {
                                self.signal = .noSignal
                                self.addBanner(Banner(
                                    text: "No audio from \(sourceName). Check System Audio Recording permission.",
                                    actionTitle: "Open Settings"
                                ) { [weak self] in
                                    self?.openSystemAudioSettings()
                                })
                            }
                        }
                    }
                    writer.start()
                    try tap.start()
                    activeTap = tap
                    appWriter = writer
                    appTempURL = appURL
                }

                var updated = targetSession
                updated.state = .recording
                updated.mode = mode
                if let sourceID = selectedSource, let entry = sources.first(where: { $0.id == sourceID }) {
                    updated.sourceAppName = entry.displayName
                }
                try await store.save(updated)
                await reloadSessions()

                recordingSessionID = updated.id
                recordingStartDate = Date()
                elapsed = 0
                capsule = .recording
                startRecordingTimer(audioFolder: audioFolder)
            } catch {
                cleanupActiveCapture()
                addBanner(Banner(text: "Failed to start recording: \(error.localizedDescription)"))
            }
        }
    }

    private func stopRecording() {
        stopRecordingTimer()
        let mic = activeMic
        let tap = activeTap
        let mw = micWriter
        let aw = appWriter
        let mURL = micTempURL
        let aURL = appTempURL
        let sessionID = recordingSessionID ?? selectedID

        activeMic = nil
        activeTap = nil
        micWriter = nil
        appWriter = nil
        micTempURL = nil
        appTempURL = nil
        recordingSessionID = nil

        mic?.stop()
        tap?.stop()

        Task {
            do {
                _ = try mw?.stopAndFlush()
                _ = try aw?.stopAndFlush()

                guard let sessionID, var session = try? await store.load(id: sessionID) else {
                    capsule = .idle
                    return
                }

                let micInput: TrackInput? = mURL.map {
                    TrackInput(url: $0, startNanos: HostClock.nanos(hostTime: mic?.firstHostTime ?? 0))
                }
                let appInput: TrackInput? = aURL.map {
                    TrackInput(url: $0, startNanos: HostClock.nanos(hostTime: tap?.firstHostTime ?? 0))
                }

                guard micInput != nil || appInput != nil else {
                    capsule = .idle
                    return
                }

                let audioFolder = resolvedAudioFolder(forRecording: false) ?? store.sessionDirectory(for: sessionID)
                let baseName = FileNaming.baseName(created: session.createdAt, title: session.title)
                let destURL = FileNaming.uniqueURL(in: audioFolder, baseName: baseName, ext: "m4a") {
                    FileManager.default.fileExists(atPath: $0.path)
                }

                let report = try Finalizer.finalize(mic: micInput, app: appInput, to: destURL)
                // Delete temp tracks only after Finalizer verification passes
                if let mURL { try? FileManager.default.removeItem(at: mURL) }
                if let aURL { try? FileManager.default.removeItem(at: aURL) }

                session.audioPath = destURL.path
                session.durationSeconds = report.durationSeconds
                session.state = .stopped
                try await store.save(session)
                await reloadSessions()
                player.load(destURL, tempDirectory: store.sessionDirectory(for: sessionID))
                capsule = .stopped
            } catch {
                addBanner(Banner(text: "Finalizing audio failed: \(error.localizedDescription)"))
                capsule = .failed("finalizing")
            }
        }
    }

    private func cleanupActiveCapture() {
        stopRecordingTimer()
        activeMic?.stop()
        activeTap?.stop()
        _ = try? micWriter?.stopAndFlush()
        _ = try? appWriter?.stopAndFlush()
        if let mURL = micTempURL { try? FileManager.default.removeItem(at: mURL) }
        if let aURL = appTempURL { try? FileManager.default.removeItem(at: aURL) }
        activeMic = nil
        activeTap = nil
        micWriter = nil
        appWriter = nil
        micTempURL = nil
        appTempURL = nil
        recordingSessionID = nil
    }

    // MARK: - Processing (Transcribe & Enhance)

    public func transcribeAndEnhance(forceRetranscribe: Bool = false) {
        guard let sessionID = selectedID else { return }
        processingTask?.cancel()
        progress = 0
        capsule = .processing(.loadingModel)

        processingTask = Task {
            let engine = WhisperEngine(modelName: settings.transcriptionModel)
            let updateProgress: @Sendable (Double) -> Void = { [weak self] value in
                Task { @MainActor [weak self] in
                    self?.progress = value
                }
            }
            let deps = ProcessingDependencies(
                transcribe: { audioURL, captureMode, vocabulary, onProgress in
                    let tempDir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ar-transcribe-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: tempDir) }
                    let orchestrator = TranscribeOrchestrator(engine: engine)
                    return try await orchestrator.transcribe(
                        audioFile: audioURL,
                        mode: captureMode,
                        tempDirectory: tempDir,
                        vocabulary: vocabulary
                    ) { fraction in
                        onProgress(fraction)
                        updateProgress(fraction)
                    }
                },
                unloadTranscriber: {
                    await engine.unload()
                },
                enhance: { [settings] segments, userNotes, onProgress in
                    guard settings.notesModel != "none" else {
                        return PipelineResult(notes: nil, warnings: [], digests: [])
                    }
                    let fm = FoundationNotesGenerator.availability()
                    guard fm.ok else {
                        return PipelineResult(notes: nil, warnings: [fm.reason ?? "Apple Intelligence unavailable."], digests: [])
                    }
                    let pipeline = NotesPipeline(generator: FoundationNotesGenerator(), counter: FMTokenCounter())
                    return await pipeline.run(segments: segments, userNotes: userNotes) { p in
                        onProgress(p)
                        let fraction = p.total > 0 ? Double(p.done) / Double(p.total) : 0
                        updateProgress(fraction)
                    }
                },
                writeMarkdown: { [settings, store] doc in
                    let notesFolder = settings.notesFolderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
                        ?? store.sessionDirectory(for: sessionID)
                    try FileManager.default.createDirectory(at: notesFolder, withIntermediateDirectories: true)
                    let baseName = FileNaming.baseName(created: doc.created, title: doc.title)
                    let audioURL = try? await store.load(id: sessionID).audioPath.map { URL(fileURLWithPath: $0) }
                    let mdURL = try SessionExporter.export(
                        document: doc,
                        baseName: baseName,
                        audioFile: audioURL,
                        notesFolder: notesFolder,
                        settings: settings
                    )
                    if settings.exportCenteredMix, let audioURL {
                        let mixURL = FileNaming.uniqueURL(in: audioURL.deletingLastPathComponent(), baseName: baseName + " (Centered)", ext: "m4a") {
                            FileManager.default.fileExists(atPath: $0.path)
                        }
                        try? CenteredMix.write(from: audioURL, to: mixURL)
                    }
                    return mdURL
                },
                loadTranscript: { [weak self] id in
                    await self?.loadTranscriptFromDisk(for: id)
                },
                saveTranscript: { [weak self] id, segs in
                    try await self?.saveTranscriptToDisk(segs, for: id)
                }
            )

            let coordinator = ProcessingCoordinator(store: store, settings: settings, deps: deps) { [weak self] stage in
                Task { @MainActor [weak self] in
                    self?.capsule = .processing(stage)
                }
            }

            do {
                try await store.saveNotes(notesText, for: sessionID)
                let finished = try await coordinator.run(sessionID: sessionID, forceRetranscribe: forceRetranscribe)
                await reloadSessions()
                transcript = loadTranscriptSync(for: sessionID) ?? []
                if !transcript.isEmpty { showInspector = true }
                capsule = capsuleState(session: finished.state, stage: nil, failedStage: finished.failure?.stage)
            } catch is CancellationError {
                await reloadSessions()
                capsule = .stopped
            } catch {
                await reloadSessions()
                capsule = .failed("processing")
                addBanner(Banner(text: "Processing failed: \(error.localizedDescription)"))
            }
        }
    }

    public func cancelProcessing() {
        processingTask?.cancel()
        processingTask = nil
    }

    public func retranscribe(_ session: Session) {
        selectedID = session.id
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            transcribeAndEnhance(forceRetranscribe: true)
        }
    }

    // MARK: - Import, Discard, Delete, Reveal

    public func importAudioPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let url = panel.url {
            importAudio(url)
        }
    }

    public func importAudio(_ url: URL) {
        guard let audioFolder = resolvedAudioFolder(forRecording: false) else { return }
        Task {
            do {
                let title = url.deletingPathExtension().lastPathComponent
                var session = try await store.create(title: title, mode: .micOnly)
                let baseName = FileNaming.baseName(created: session.createdAt, title: title)
                let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension
                let dest = FileNaming.uniqueURL(in: audioFolder, baseName: baseName, ext: ext) {
                    FileManager.default.fileExists(atPath: $0.path)
                }
                try FileManager.default.copyItem(at: url, to: dest)
                session.audioPath = dest.path
                session.state = .stopped
                try await store.save(session)
                await reloadSessions()
                selectedID = session.id
                player.load(dest, tempDirectory: store.sessionDirectory(for: session.id))
                capsule = .stopped
            } catch {
                addBanner(Banner(text: "Import failed: \(error.localizedDescription)"))
            }
        }
    }

    public func confirmDiscard() {
        showDiscardConfirmation = true
    }

    public func performDiscard() {
        showDiscardConfirmation = false
        guard let sessionID = selectedID else { return }
        Task {
            if var s = try? await store.load(id: sessionID) {
                if let audioPath = s.audioPath {
                    try? FileManager.default.removeItem(atPath: audioPath)
                }
                s.audioPath = nil
                s.durationSeconds = 0
                s.state = .idle
                try? await store.save(s)
                await reloadSessions()
                player.load(nil)
                capsule = .idle
            }
        }
    }

    public func requestDelete(_ session: Session) {
        sessionToDelete = session
    }

    public func performDelete(_ session: Session) {
        sessionToDelete = nil
        Task {
            try? await store.delete(id: session.id)
            await reloadSessions()
            if selectedID == session.id {
                selectedID = sessions.first?.id
            }
        }
    }

    public func reveal(_ session: Session? = nil) {
        let target = session ?? selectedSession
        if let md = target?.notesPath {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: md)])
        } else if let audio = target?.audioPath {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: audio)])
        } else if let target {
            NSWorkspace.shared.activateFileViewerSelecting([store.sessionDirectory(for: target.id)])
        }
    }

    public func openNotesFolder() {
        if let path = settings.notesFolderPath {
            NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
        }
    }

    public func openAudioFolder() {
        if let path = settings.audioFolderPath {
            NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
        }
    }

    // MARK: - Folders & Settings

    public func chooseNotesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            settings.notesFolderPath = url.path
            checkFolderStatusBanner(url: url, label: "Notes folder") { [weak self] in self?.chooseNotesFolder() }
        }
    }

    public func chooseAudioFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            settings.audioFolderPath = url.path
            checkFolderStatusBanner(url: url, label: "Audio folder") { [weak self] in self?.chooseAudioFolder() }
        }
    }

    public func openSystemAudioSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Private Helpers

    private func resolvedAudioFolder(forRecording: Bool) -> URL? {
        guard let path = settings.audioFolderPath else {
            if forRecording {
                addBanner(Banner(text: "Audio folder is not configured.", actionTitle: "Choose folder…") { [weak self] in
                    self?.chooseAudioFolder()
                })
            }
            return nil
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let status = FolderCheck.status(of: url)
        if status != .ok {
            addBanner(Banner(text: "Audio folder is unavailable (\(status)).", actionTitle: "Choose folder…") { [weak self] in
                self?.chooseAudioFolder()
            })
            return nil
        }
        return url
    }

    private func checkFolderStatusBanner(url: URL, label: String, action: @escaping @MainActor @Sendable () -> Void) {
        let status = FolderCheck.status(of: url)
        if status != .ok {
            addBanner(Banner(text: "\(label) is unavailable (\(status)).", actionTitle: "Choose folder…", action: action))
        }
    }

    private func checkDiskSpaceOK(at url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let bytes = values?.volumeAvailableCapacityForImportantUsage {
            let mb = bytes / (1024 * 1024)
            if mb < 200 {
                addBanner(Banner(text: "Disk space critically low (< 200 MB). Cannot start recording."))
                return false
            }
            if mb < 1024 {
                addBanner(Banner(text: "Disk space low (< 1 GB free)."))
            }
        }
        return true
    }

    private func locateMissingAudio(for sessionID: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                if var s = try? await store.load(id: sessionID) {
                    s.audioPath = url.path
                    try? await store.save(s)
                    await reloadSessions()
                    if selectedID == sessionID {
                        player.load(url, tempDirectory: store.sessionDirectory(for: sessionID))
                    }
                }
            }
        }
    }

    private func startRecordingTimer(audioFolder: URL) {
        stopRecordingTimer()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartDate else { return }
                self.elapsed = Date().timeIntervalSince(start)
                if let bytes = (try? audioFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
                   bytes < 200 * 1024 * 1024 {
                    self.addBanner(Banner(text: "Disk space below 200 MB. Stopping recording gracefully."))
                    self.stopRecording()
                }
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }

    private func scheduleSettingsSave() {
        settingsSaveTask?.cancel()
        let snapshot = settings
        settingsSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            try? await settingsStore.save(snapshot)
        }
    }

    private func saveSettingsNow() {
        settingsSaveTask?.cancel()
        let snapshot = settings
        Task { try? await settingsStore.save(snapshot) }
    }

    private func scheduleNotesAutosave() {
        notesSaveTask?.cancel()
        guard let sessionID = selectedID else { return }
        let snapshot = notesText
        notesSaveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            try? await store.saveNotes(snapshot, for: sessionID)
        }
    }

    private func loadTranscriptSync(for id: UUID) -> [TranscriptSegment]? {
        let url = store.sessionDirectory(for: id).appendingPathComponent("transcript.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([TranscriptSegment].self, from: data)
    }

    private func loadTranscriptFromDisk(for id: UUID) -> [TranscriptSegment]? {
        loadTranscriptSync(for: id)
    }

    private func saveTranscriptToDisk(_ segments: [TranscriptSegment], for id: UUID) throws {
        let dir = store.sessionDirectory(for: id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(segments)
        try data.write(to: dir.appendingPathComponent("transcript.json"), options: .atomic)
    }

    private func addBanner(_ banner: Banner) {
        if !banners.contains(where: { $0.text == banner.text }) {
            banners.append(banner)
        }
    }

    private var capsuleAnnouncement: String {
        switch capsule {
        case .idle: "Ready to record"
        case .armed: "Armed"
        case .recording: "Recording started"
        case .stopped: "Recording stopped"
        case .processing(let stage): stage.title
        case .done: "Processing complete"
        case .failed(let stage): "Failed at \(stage)"
        }
    }
}
