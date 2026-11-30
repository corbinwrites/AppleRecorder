import SwiftUI
import Core
import Capture

struct RecordCapsule: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                content
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .fixedSize(horizontal: true, vertical: true)
            .glassEffect(.regular, in: .capsule)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var content: some View {
        switch model.capsule {
        case .idle, .armed:
            Button {
                model.toggleRecording()
            } label: {
                Label("Record", systemImage: "record.circle")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(model.needsConsent)
            .accessibilityLabel("Record")

            ModeMenu()
            if model.mode.hasApp {
                SourceMenu()
            }
            if model.mode.hasMic {
                MicMenu()
            }
            SignalBadge()

        case .recording:
            HStack(spacing: 5) {
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(.red)
                Text("Recording")
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Recording")

            TimerText()
            LevelMeters()
            if model.mode == .micOnly {
                Text("Room")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Button {
                model.toggleRecording()
            } label: {
                Label("Stop", systemImage: "stop.fill")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop Recording")

        case .stopped:
            Button("Transcribe & Enhance") {
                model.transcribeAndEnhance()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Transcribe and Enhance")

            Button("Discard", role: .destructive) {
                model.confirmDiscard()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Discard Recording")

            if let duration = model.selectedSession?.durationSeconds, duration > 0 {
                Text(Timecode.string(duration))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

        case .processing(let stage):
            StageProgressView(stage: stage, progress: model.progress)
            Button("Cancel") {
                model.cancelProcessing()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel Processing")

        case .done:
            Label("Saved", systemImage: "checkmark.circle")
                .accessibilityLabel("Saved")
            Button("Reveal") {
                model.reveal()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reveal in Finder")
            Button("Re-transcribe") {
                model.transcribeAndEnhance(forceRetranscribe: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Re-transcribe")

        case .failed(let stage):
            Text("Failed at \(stage)")
                .foregroundStyle(.secondary)
            Button("Retry") {
                model.transcribeAndEnhance()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Retry from \(stage)")
        }
    }
}

struct ModeMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("Mode", selection: $model.mode) {
            Text("App + Mic").tag(CaptureMode.appAndMic)
            Text("Mic only").tag(CaptureMode.micOnly)
            Text("App only").tag(CaptureMode.appOnly)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .accessibilityLabel("Capture Mode")
    }
}

struct SourceMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("Source", selection: $model.selectedSource) {
            if model.sources.isEmpty {
                Text("No apps").tag(Optional<String>.none)
            }
            ForEach(model.sources) { entry in
                Text(entry.displayName + (entry.isRunningOutput ? "  ●" : ""))
                    .tag(Optional(entry.id))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .disabled(!model.mode.hasApp)
        .accessibilityLabel("Source App")
    }
}

struct MicMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("Microphone", selection: $model.selectedMicID) {
            Text("Default Mic").tag(Optional<UInt32>.none)
            ForEach(model.micDevices) { device in
                Text(device.name).tag(Optional(device.id))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .accessibilityLabel("Microphone Input")
    }
}

struct SignalBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.signal {
        case .ok:
            Label("Source OK", systemImage: "checkmark.circle")
                .font(.caption)
                .lineLimit(1)
        case .noSignal:
            Label("No signal", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .unknown:
            Label("Ready", systemImage: "waveform")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

struct TimerText: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Text(Timecode.string(model.elapsed))
            .monospacedDigit()
            .lineLimit(1)
            .accessibilityLabel("Elapsed time \(Timecode.string(model.elapsed))")
    }
}

struct LevelMeters: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            if model.mode.hasMic {
                VUMeterBar(label: "Mic", level: model.levels.mic)
            }
            if model.mode.hasApp {
                VUMeterBar(label: "App", level: model.levels.app)
            }
        }
        .accessibilityLabel("Input levels")
    }
}

struct VUMeterBar: View {
    let label: String
    let level: Float
    private let segments = 8

    private var normalized: Double {
        guard level > 0.0001 else { return 0 }
        let db = 20.0 * log10(Double(level))
        return min(1.0, max(0.0, (db + 55.0) / 55.0))
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 2) {
                ForEach(0..<segments, id: \.self) { index in
                    let threshold = Double(index + 1) / Double(segments)
                    let active = normalized >= threshold
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(segmentColor(index: index, active: active))
                        .frame(width: 3, height: 11)
                }
            }
            .animation(.easeOut(duration: 0.08), value: normalized)
        }
    }

    private func segmentColor(index: Int, active: Bool) -> Color {
        guard active else { return Color.primary.opacity(0.15) }
        if index >= segments - 2 { return .red }
        if index >= segments - 4 { return .yellow }
        return .green
    }
}

struct StageProgressView: View {
    let stage: ProcessingStage
    let progress: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(stage.title).font(.headline)
            Text(ProgressBar.text(fraction: progress))
                .font(.system(.caption, design: .monospaced))
            Text("Recording and notes are safe.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
